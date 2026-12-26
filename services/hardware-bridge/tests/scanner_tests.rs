use std::collections::VecDeque;

use hardware_bridge::{
    ConnectionState, DeviceId, DeviceInfo, DeviceKind, FrameDelimiter, ScannerAdapter,
    ScannerDecoderConfig, ScannerError, ScannerFrame, ScannerFrameDecoder, TransportError,
    TransportErrorKind, PROTOCOL_VERSION,
};

struct SyntheticScanner {
    info: DeviceInfo,
    state: ConnectionState,
    chunks: VecDeque<Result<Option<Vec<u8>>, TransportError>>,
}

impl SyntheticScanner {
    fn new(chunks: Vec<Result<Option<Vec<u8>>, TransportError>>) -> Self {
        Self {
            info: DeviceInfo {
                id: DeviceId::new("scanner-sim-01").unwrap(),
                kind: DeviceKind::Scanner,
                label: "Synthetic HID/Serial Scanner".to_string(),
                protocol_version: PROTOCOL_VERSION,
            },
            state: ConnectionState::Ready,
            chunks: chunks.into(),
        }
    }
}

impl ScannerAdapter for SyntheticScanner {
    fn device_info(&self) -> &DeviceInfo {
        &self.info
    }

    fn connection_state(&self) -> ConnectionState {
        self.state
    }

    fn read_chunk(&mut self) -> Result<Option<Vec<u8>>, TransportError> {
        match self.chunks.pop_front() {
            Some(Ok(chunk)) => Ok(chunk),
            Some(Err(err)) => {
                if err.is_disconnection() {
                    self.state = ConnectionState::Disconnected;
                }
                Err(err)
            }
            None => Ok(None),
        }
    }
}

#[test]
fn decodes_fragmented_and_batched_frames_across_crlf_split() {
    let mut decoder = ScannerFrameDecoder::new(ScannerDecoderConfig::default()).unwrap();

    // Fragmented 1-by-1 and split across \r | \n
    assert!(decoder.push_chunk(b"77012").is_empty());
    assert!(decoder.push_chunk(b"34567890\r").is_empty());
    let first = decoder.push_chunk(b"\n770999\n200001\r\n");

    assert_eq!(
        first,
        vec![
            Ok(ScannerFrame {
                code: "7701234567890".to_string(),
                raw_len: 13
            }),
            Ok(ScannerFrame {
                code: "770999".to_string(),
                raw_len: 6
            }),
            Ok(ScannerFrame {
                code: "200001".to_string(),
                raw_len: 6
            }),
        ]
    );
    assert_eq!(decoder.pending_bytes(), 0);
}

#[test]
fn exact_max_frame_bytes_with_crlf_succeeds_and_plus_one_recovers() {
    let config = ScannerDecoderConfig {
        max_frame_bytes: 8,
        delimiter: FrameDelimiter::Newline,
        reject_empty_frames: true,
        ascii_printable_only: true,
    };
    let mut decoder = ScannerFrameDecoder::new(config).unwrap();

    // Exact boundary: 8 bytes + \r\n must succeed
    let exact = decoder.push_chunk(b"12345678\r\n");
    assert_eq!(
        exact,
        vec![Ok(ScannerFrame {
            code: "12345678".to_string(),
            raw_len: 8
        })]
    );

    // Overflow: 9+ bytes before delimiter -> FrameTooLong, discard tail, then next valid frame succeeds
    let overflow = decoder.push_chunk(b"123456789012345\n98765432\n");
    assert_eq!(
        overflow,
        vec![
            Err(ScannerError::FrameTooLong {
                max_bytes: 8,
                observed_bytes: 9
            }),
            Ok(ScannerFrame {
                code: "98765432".to_string(),
                raw_len: 8
            }),
        ]
    );
}

#[test]
fn rejects_empty_frames_invalid_chars_and_bad_configs() {
    assert!(matches!(
        ScannerFrameDecoder::new(ScannerDecoderConfig {
            max_frame_bytes: 0,
            ..Default::default()
        }),
        Err(ScannerError::InvalidConfig { .. })
    ));
    assert!(matches!(
        ScannerFrameDecoder::new(ScannerDecoderConfig {
            max_frame_bytes: 4097,
            ..Default::default()
        }),
        Err(ScannerError::InvalidConfig { .. })
    ));

    let mut decoder = ScannerFrameDecoder::new(ScannerDecoderConfig::default()).unwrap();
    let res = decoder.push_chunk(b"\n\r\n   \n770\x01123\n");
    assert_eq!(
        res,
        vec![
            Err(ScannerError::EmptyFrame),
            Err(ScannerError::EmptyFrame),
            Err(ScannerError::EmptyFrame),
            Err(ScannerError::InvalidCharacter {
                byte: 0x01,
                position: 3
            }),
        ]
    );
}

#[test]
fn surfaces_disconnection_and_incomplete_trailing_bytes() {
    let mut decoder = ScannerFrameDecoder::new(ScannerDecoderConfig::default()).unwrap();
    let mut scanner = SyntheticScanner::new(vec![
        Ok(Some(b"770111".to_vec())),
        Err(TransportError::disconnected(
            "scanner-sim-01",
            "read_chunk",
            "USB cable unplugged",
        )),
    ]);

    let frames = scanner.poll_frames(&mut decoder).unwrap();
    assert!(frames.is_empty());
    assert_eq!(decoder.pending_bytes(), 6);

    let err = scanner.poll_frames(&mut decoder).unwrap_err();
    assert!(err.is_disconnection());
    assert_eq!(err.kind, TransportErrorKind::Disconnected);
    assert_eq!(scanner.connection_state(), ConnectionState::Disconnected);
    // Decoder was reset on disconnect by poll_frames
    assert_eq!(decoder.pending_bytes(), 0);

    // Direct on_disconnect reports incomplete bytes explicitly
    decoder.push_chunk(b"PARTIAL");
    assert_eq!(
        decoder.on_disconnect(),
        Err(ScannerError::IncompleteFrameOnDisconnect { pending_bytes: 7 })
    );
    assert_eq!(decoder.on_disconnect(), Ok(()));
}
