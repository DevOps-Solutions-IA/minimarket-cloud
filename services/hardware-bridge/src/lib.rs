#![forbid(unsafe_code)]
#![cfg_attr(
    not(test),
    deny(clippy::unwrap_used, clippy::expect_used, clippy::panic)
)]

pub mod contracts;
pub mod error;
pub mod printer;
pub mod scale;
pub mod scanner;

pub use contracts::{
    sha256, ConnectionState, DeviceId, DeviceInfo, DeviceKind, PrinterCapabilities,
    ScaleCapabilities, PROTOCOL_VERSION,
};
pub use error::{
    BridgeError, PrinterError, ScaleError, ScannerError, TransportError, TransportErrorKind,
};
pub use printer::{
    IdempotencyKey, LineAlignment, PrintAck, PrintDocument, PrintJobId, PrintJobRecord,
    PrintJobState, PrintLine, PrintSpooler, PrinterAdapter, SubmitOutcome,
};
pub use scale::{
    normalize_scale_reading, parse_decimal_weight_to_mg, quantize_half_up_mg, NormalizedWeight,
    RawScaleReading, ScaleAdapter, ScaleNormalizationConfig, StabilityState, StabilityTracker,
    WeightUnit,
};
pub use scanner::{
    FrameDelimiter, ScannerAdapter, ScannerDecoderConfig, ScannerFrame, ScannerFrameDecoder,
};
