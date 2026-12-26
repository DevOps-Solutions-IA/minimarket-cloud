use crate::contracts::{ConnectionState, DeviceInfo};
use crate::error::{ScannerError, TransportError};

/// Supported frame termination strategies for barcode/HID/serial scanner streams.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FrameDelimiter {
    /// Terminates on `\n`, stripping an optional preceding `\r`.
    Newline,
    /// Terminates on `\r`.
    CarriageReturn,
    /// Terminates strictly on the two-byte sequence `\r\n`.
    CrLf,
    /// Terminates on a single custom control byte (e.g. `0x03` ETX).
    Custom(u8),
}

/// Configuration for [`ScannerFrameDecoder`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ScannerDecoderConfig {
    pub max_frame_bytes: usize,
    pub delimiter: FrameDelimiter,
    pub reject_empty_frames: bool,
    pub ascii_printable_only: bool,
}

impl Default for ScannerDecoderConfig {
    fn default() -> Self {
        Self {
            max_frame_bytes: 128,
            delimiter: FrameDelimiter::Newline,
            reject_empty_frames: true,
            ascii_printable_only: true,
        }
    }
}

impl ScannerDecoderConfig {
    pub fn validate(&self) -> Result<(), ScannerError> {
        if self.max_frame_bytes == 0 {
            return Err(ScannerError::InvalidConfig {
                detail: "max_frame_bytes must be greater than 0".to_string(),
            });
        }
        if self.max_frame_bytes > 4096 {
            return Err(ScannerError::InvalidConfig {
                detail: "max_frame_bytes must not exceed 4096".to_string(),
            });
        }
        Ok(())
    }
}

/// Validated, decoded scanner payload.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ScannerFrame {
    pub code: String,
    pub raw_len: usize,
}

/// Stateful, bounded frame decoder supporting arbitrary byte fragmentation.
///
/// Guarantees:
/// - Never buffers more than `max_frame_bytes` payload bytes.
/// - Recovers cleanly from oversized frames by discarding until the next delimiter.
/// - Handles `\r\n` split across chunk boundaries.
/// - Surfaces incomplete buffered frames explicitly on disconnect.
#[derive(Debug, Clone)]
pub struct ScannerFrameDecoder {
    config: ScannerDecoderConfig,
    buffer: Vec<u8>,
    pending_cr: bool,
    discarding_until_delimiter: bool,
    discarded_bytes: usize,
}

impl ScannerFrameDecoder {
    pub fn new(config: ScannerDecoderConfig) -> Result<Self, ScannerError> {
        config.validate()?;
        Ok(Self {
            config,
            buffer: Vec::with_capacity(config.max_frame_bytes.min(256)),
            pending_cr: false,
            discarding_until_delimiter: false,
            discarded_bytes: 0,
        })
    }

    pub fn config(&self) -> ScannerDecoderConfig {
        self.config
    }

    pub fn pending_bytes(&self) -> usize {
        self.buffer.len() + usize::from(self.pending_cr) + self.discarded_bytes
    }

    /// Feeds a single byte into the decoder, returning a frame or error when a boundary is reached
    /// or when the bounded buffer overflows.
    pub fn push_byte(&mut self, byte: u8) -> Option<Result<ScannerFrame, ScannerError>> {
        if self.discarding_until_delimiter {
            if self.is_delimiter_while_discarding(byte) {
                self.discarding_until_delimiter = false;
                self.discarded_bytes = 0;
                self.pending_cr = false;
            } else {
                self.discarded_bytes = self.discarded_bytes.saturating_add(1);
            }
            return None;
        }

        match self.config.delimiter {
            FrameDelimiter::Newline => {
                if byte == b'\n' {
                    self.pending_cr = false;
                    return Some(self.finalize_frame());
                }
                if byte == b'\r' {
                    // Defer storing '\r' only if we might exceed max_frame_bytes?
                    // Actually, store '\r' only if within bounds; if '\n' follows, it's stripped.
                    // Better: track pending_cr so a max-length payload + "\r\n" never overflows.
                    if self.pending_cr {
                        // Previous '\r' was part of payload.
                        if let Err(err) = self.push_payload_byte(b'\r') {
                            return Some(Err(err));
                        }
                    }
                    self.pending_cr = true;
                    return None;
                }
                if self.pending_cr {
                    self.pending_cr = false;
                    if let Err(err) = self.push_payload_byte(b'\r') {
                        return Some(Err(err));
                    }
                }
                if let Err(err) = self.push_payload_byte(byte) {
                    return Some(Err(err));
                }
                None
            }
            FrameDelimiter::CarriageReturn => {
                if byte == b'\r' {
                    Some(self.finalize_frame())
                } else if let Err(err) = self.push_payload_byte(byte) {
                    Some(Err(err))
                } else {
                    None
                }
            }
            FrameDelimiter::CrLf => {
                if self.pending_cr {
                    self.pending_cr = false;
                    if byte == b'\n' {
                        return Some(self.finalize_frame());
                    }
                    if let Err(err) = self.push_payload_byte(b'\r') {
                        return Some(Err(err));
                    }
                    if byte == b'\r' {
                        self.pending_cr = true;
                        return None;
                    }
                    if let Err(err) = self.push_payload_byte(byte) {
                        return Some(Err(err));
                    }
                    return None;
                }
                if byte == b'\r' {
                    self.pending_cr = true;
                    return None;
                }
                if let Err(err) = self.push_payload_byte(byte) {
                    return Some(Err(err));
                }
                None
            }
            FrameDelimiter::Custom(delim) => {
                if byte == delim {
                    Some(self.finalize_frame())
                } else if let Err(err) = self.push_payload_byte(byte) {
                    Some(Err(err))
                } else {
                    None
                }
            }
        }
    }

    /// Feeds an arbitrary chunk of bytes and collects all decoded frames and errors in order.
    pub fn push_chunk(&mut self, chunk: &[u8]) -> Vec<Result<ScannerFrame, ScannerError>> {
        let mut results = Vec::new();
        for &byte in chunk {
            if let Some(outcome) = self.push_byte(byte) {
                results.push(outcome);
            }
        }
        results
    }

    /// Must be called when the underlying transport disconnects.
    ///
    /// Clears internal state and returns `Err(IncompleteFrameOnDisconnect)` if partial bytes were buffered.
    pub fn on_disconnect(&mut self) -> Result<(), ScannerError> {
        let pending = self.pending_bytes();
        self.reset();
        if pending > 0 {
            Err(ScannerError::IncompleteFrameOnDisconnect {
                pending_bytes: pending,
            })
        } else {
            Ok(())
        }
    }

    pub fn reset(&mut self) {
        self.buffer.clear();
        self.pending_cr = false;
        self.discarding_until_delimiter = false;
        self.discarded_bytes = 0;
    }

    fn is_delimiter_while_discarding(&mut self, byte: u8) -> bool {
        match self.config.delimiter {
            FrameDelimiter::Newline => byte == b'\n',
            FrameDelimiter::CarriageReturn => byte == b'\r',
            FrameDelimiter::CrLf => {
                if self.pending_cr && byte == b'\n' {
                    self.pending_cr = false;
                    true
                } else {
                    self.pending_cr = byte == b'\r';
                    false
                }
            }
            FrameDelimiter::Custom(delim) => byte == delim,
        }
    }

    fn push_payload_byte(&mut self, byte: u8) -> Result<(), ScannerError> {
        if self.buffer.len() >= self.config.max_frame_bytes {
            let observed = self.buffer.len().saturating_add(1);
            self.buffer.clear();
            self.pending_cr = false;
            self.discarding_until_delimiter = true;
            self.discarded_bytes = observed;
            return Err(ScannerError::FrameTooLong {
                max_bytes: self.config.max_frame_bytes,
                observed_bytes: observed,
            });
        }
        self.buffer.push(byte);
        Ok(())
    }

    fn finalize_frame(&mut self) -> Result<ScannerFrame, ScannerError> {
        let raw_len = self.buffer.len();
        if raw_len == 0 {
            if self.config.reject_empty_frames {
                return Err(ScannerError::EmptyFrame);
            }
            return Ok(ScannerFrame {
                code: String::new(),
                raw_len: 0,
            });
        }

        if self.config.ascii_printable_only {
            for (pos, &b) in self.buffer.iter().enumerate() {
                if !(0x20..=0x7E).contains(&b) {
                    self.buffer.clear();
                    return Err(ScannerError::InvalidCharacter {
                        byte: b,
                        position: pos,
                    });
                }
            }
        }

        let code = match std::str::from_utf8(&self.buffer) {
            Ok(s) => s.to_string(),
            Err(_) => {
                self.buffer.clear();
                return Err(ScannerError::InvalidEncoding);
            }
        };
        self.buffer.clear();

        if self.config.reject_empty_frames && code.trim().is_empty() {
            return Err(ScannerError::EmptyFrame);
        }

        Ok(ScannerFrame { code, raw_len })
    }
}

/// Vendor-neutral contract for scanner adapters.
pub trait ScannerAdapter {
    fn device_info(&self) -> &DeviceInfo;
    fn connection_state(&self) -> ConnectionState;

    /// Reads raw transport bytes if available. Disconnection must return `TransportErrorKind::Disconnected`.
    fn read_chunk(&mut self) -> Result<Option<Vec<u8>>, TransportError>;

    /// Convenience helper combining transport polling with bounded frame decoding.
    fn poll_frames(
        &mut self,
        decoder: &mut ScannerFrameDecoder,
    ) -> Result<Vec<Result<ScannerFrame, ScannerError>>, TransportError> {
        match self.read_chunk() {
            Ok(Some(chunk)) => Ok(decoder.push_chunk(&chunk)),
            Ok(None) => Ok(Vec::new()),
            Err(err) => {
                if err.is_disconnection() {
                    let _ = decoder.on_disconnect();
                }
                Err(err)
            }
        }
    }
}
