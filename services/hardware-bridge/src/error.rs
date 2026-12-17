use core::fmt;
use std::error::Error;

/// Classification of transport-level failures across hardware adapters.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TransportErrorKind {
    Disconnected,
    Timeout,
    Busy,
    PermissionDenied,
    DeviceNotFound,
    Io,
    ProtocolMismatch,
}

/// Explicit transport and disconnection error surfaced by hardware adapters.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TransportError {
    pub kind: TransportErrorKind,
    pub device_id: Option<String>,
    pub operation: &'static str,
    pub detail: String,
}

impl TransportError {
    pub fn disconnected(
        device_id: impl Into<String>,
        operation: &'static str,
        detail: impl Into<String>,
    ) -> Self {
        Self {
            kind: TransportErrorKind::Disconnected,
            device_id: Some(device_id.into()),
            operation,
            detail: detail.into(),
        }
    }

    pub fn timeout(
        device_id: Option<String>,
        operation: &'static str,
        detail: impl Into<String>,
    ) -> Self {
        Self {
            kind: TransportErrorKind::Timeout,
            device_id,
            operation,
            detail: detail.into(),
        }
    }

    pub fn new(
        kind: TransportErrorKind,
        device_id: Option<String>,
        operation: &'static str,
        detail: impl Into<String>,
    ) -> Self {
        Self {
            kind,
            device_id,
            operation,
            detail: detail.into(),
        }
    }

    pub fn is_disconnection(&self) -> bool {
        matches!(
            self.kind,
            TransportErrorKind::Disconnected | TransportErrorKind::DeviceNotFound
        )
    }

    pub fn is_retryable(&self) -> bool {
        matches!(
            self.kind,
            TransportErrorKind::Timeout | TransportErrorKind::Busy | TransportErrorKind::Io
        )
    }
}

impl fmt::Display for TransportError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match &self.device_id {
            Some(id) => write!(
                f,
                "transport {:?} on device '{}' during '{}': {}",
                self.kind, id, self.operation, self.detail
            ),
            None => write!(
                f,
                "transport {:?} during '{}': {}",
                self.kind, self.operation, self.detail
            ),
        }
    }
}

impl Error for TransportError {}

/// Errors produced by bounded scanner frame decoding and scanner adapters.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ScannerError {
    InvalidConfig {
        detail: String,
    },
    FrameTooLong {
        max_bytes: usize,
        observed_bytes: usize,
    },
    EmptyFrame,
    InvalidEncoding,
    InvalidCharacter {
        byte: u8,
        position: usize,
    },
    IncompleteFrameOnDisconnect {
        pending_bytes: usize,
    },
    Transport(TransportError),
}

impl From<TransportError> for ScannerError {
    fn from(err: TransportError) -> Self {
        Self::Transport(err)
    }
}

impl fmt::Display for ScannerError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidConfig { detail } => write!(f, "invalid scanner config: {detail}"),
            Self::FrameTooLong {
                max_bytes,
                observed_bytes,
            } => write!(
                f,
                "scanner frame exceeded max_bytes={max_bytes} (observed {observed_bytes})"
            ),
            Self::EmptyFrame => write!(f, "scanner emitted an empty frame"),
            Self::InvalidEncoding => write!(f, "scanner frame is not valid UTF-8/ASCII"),
            Self::InvalidCharacter { byte, position } => {
                write!(
                    f,
                    "invalid scanner byte 0x{byte:02X} at position {position}"
                )
            }
            Self::IncompleteFrameOnDisconnect { pending_bytes } => write!(
                f,
                "scanner disconnected with {pending_bytes} trailing bytes in incomplete frame"
            ),
            Self::Transport(err) => write!(f, "{err}"),
        }
    }
}

impl Error for ScannerError {
    fn source(&self) -> Option<&(dyn Error + 'static)> {
        match self {
            Self::Transport(err) => Some(err),
            _ => None,
        }
    }
}

/// Errors produced by scale normalization, stability validation, and scale adapters.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ScaleError {
    InvalidConfig { detail: String },
    NegativeGrossWeight { gross_mg: i64 },
    NegativeTare { tare_mg: i64 },
    TareExceedsGross { gross_mg: i64, tare_mg: i64 },
    UnstableReading { state: &'static str },
    Overload,
    Underload,
    ZeroNetWeight,
    InvalidResolution { resolution_mg: u64 },
    Overflow,
    InvalidDecimal { input: String },
    InsufficientStableSamples { required: usize, observed: usize },
    Transport(TransportError),
}

impl From<TransportError> for ScaleError {
    fn from(err: TransportError) -> Self {
        Self::Transport(err)
    }
}

impl fmt::Display for ScaleError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidConfig { detail } => write!(f, "invalid scale config: {detail}"),
            Self::NegativeGrossWeight { gross_mg } => {
                write!(f, "negative gross weight is invalid: {gross_mg} mg")
            }
            Self::NegativeTare { tare_mg } => {
                write!(f, "negative tare weight is invalid: {tare_mg} mg")
            }
            Self::TareExceedsGross { gross_mg, tare_mg } => write!(
                f,
                "tare ({tare_mg} mg) exceeds gross weight ({gross_mg} mg)"
            ),
            Self::UnstableReading { state } => {
                write!(f, "scale reading is not stable: {state}")
            }
            Self::Overload => write!(f, "scale reported overload"),
            Self::Underload => write!(f, "scale reported underload"),
            Self::ZeroNetWeight => write!(f, "net weight must be greater than zero"),
            Self::InvalidResolution { resolution_mg } => {
                write!(f, "invalid scale resolution: {resolution_mg} mg")
            }
            Self::Overflow => write!(f, "arithmetic overflow in weight normalization"),
            Self::InvalidDecimal { input } => write!(f, "invalid decimal weight '{input}'"),
            Self::InsufficientStableSamples { required, observed } => write!(
                f,
                "insufficient stable scale samples: required {required}, observed {observed}"
            ),
            Self::Transport(err) => write!(f, "{err}"),
        }
    }
}

impl Error for ScaleError {
    fn source(&self) -> Option<&(dyn Error + 'static)> {
        match self {
            Self::Transport(err) => Some(err),
            _ => None,
        }
    }
}

/// Errors produced by print job identity, idempotency, state transitions, and printer adapters.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PrinterError {
    InvalidConfig {
        detail: String,
    },
    InvalidIdempotencyKey {
        reason: String,
    },
    EmptyDocument,
    DocumentTooLarge {
        max_lines: usize,
        actual_lines: usize,
    },
    JobNotFound {
        job_id: String,
    },
    IdempotencyConflict {
        key: String,
    },
    AlreadyCompleted {
        job_id: String,
    },
    MaxRetriesExceeded {
        job_id: String,
        max_attempts: u32,
    },
    InvalidStateTransition {
        job_id: String,
        from: &'static str,
        to: &'static str,
    },
    UnsupportedCapability {
        capability: &'static str,
    },
    Transport(TransportError),
}

impl From<TransportError> for PrinterError {
    fn from(err: TransportError) -> Self {
        Self::Transport(err)
    }
}

impl fmt::Display for PrinterError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidConfig { detail } => write!(f, "invalid printer config: {detail}"),
            Self::InvalidIdempotencyKey { reason } => {
                write!(f, "invalid print idempotency key: {reason}")
            }
            Self::EmptyDocument => write!(f, "print document must contain at least one line"),
            Self::DocumentTooLarge {
                max_lines,
                actual_lines,
            } => write!(
                f,
                "print document has {actual_lines} lines, exceeding max_lines={max_lines}"
            ),
            Self::JobNotFound { job_id } => write!(f, "print job '{job_id}' not found"),
            Self::IdempotencyConflict { key } => write!(
                f,
                "idempotency key '{key}' already exists with a different payload digest"
            ),
            Self::AlreadyCompleted { job_id } => {
                write!(f, "print job '{job_id}' is already completed; use a new idempotency key for explicit reprint")
            }
            Self::MaxRetriesExceeded {
                job_id,
                max_attempts,
            } => write!(
                f,
                "print job '{job_id}' reached max_attempts={max_attempts}"
            ),
            Self::InvalidStateTransition { job_id, from, to } => write!(
                f,
                "invalid state transition for print job '{job_id}': {from} -> {to}"
            ),
            Self::UnsupportedCapability { capability } => {
                write!(f, "printer does not support capability '{capability}'")
            }
            Self::Transport(err) => write!(f, "{err}"),
        }
    }
}

impl Error for PrinterError {
    fn source(&self) -> Option<&(dyn Error + 'static)> {
        match self {
            Self::Transport(err) => Some(err),
            _ => None,
        }
    }
}

/// Unified error type for the hardware bridge core.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum BridgeError {
    Transport(TransportError),
    Scanner(ScannerError),
    Scale(ScaleError),
    Printer(PrinterError),
}

impl From<TransportError> for BridgeError {
    fn from(err: TransportError) -> Self {
        Self::Transport(err)
    }
}

impl From<ScannerError> for BridgeError {
    fn from(err: ScannerError) -> Self {
        Self::Scanner(err)
    }
}

impl From<ScaleError> for BridgeError {
    fn from(err: ScaleError) -> Self {
        Self::Scale(err)
    }
}

impl From<PrinterError> for BridgeError {
    fn from(err: PrinterError) -> Self {
        Self::Printer(err)
    }
}

impl fmt::Display for BridgeError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Transport(err) => write!(f, "{err}"),
            Self::Scanner(err) => write!(f, "{err}"),
            Self::Scale(err) => write!(f, "{err}"),
            Self::Printer(err) => write!(f, "{err}"),
        }
    }
}

impl Error for BridgeError {
    fn source(&self) -> Option<&(dyn Error + 'static)> {
        match self {
            Self::Transport(err) => Some(err),
            Self::Scanner(err) => Some(err),
            Self::Scale(err) => Some(err),
            Self::Printer(err) => Some(err),
        }
    }
}
