# hardware-bridge (F01 / B13 partial)

Zero-dependency Rust protocol core for Minimarket Cloud's local hardware bridge.

## Implemented Scope
- `scanner`: Bounded frame decoder (`ScannerFrameDecoder`) supporting arbitrary byte fragmentation, `\r\n` split across chunks, overflow recovery, and `ScannerAdapter` contract.
- `scale`: Exact milligram (`i64`) decimal parsing (`parse_decimal_weight_to_mg`), resolution quantization (`quantize_half_up_mg`), gross/tare/net validation (`normalize_scale_reading`), multi-sample stability tracking (`StabilityTracker`), and `ScaleAdapter` contract.
- `printer`: Vendor-neutral `PrintDocument` with deterministic SHA-256 `payload_digest`, `IdempotencyKey`, `PrintSpooler` state machine preventing silent duplication, and `PrinterAdapter` contract.
- `error` / `contracts`: Explicit `TransportError` (including disconnection and retryability), device metadata, and `PROTOCOL_VERSION`.

## Verification
```bash
cargo fmt --check
cargo clippy --offline --all-targets -- -D warnings
cargo test --offline
```

## Pending (B13 remains PARTIAL)
- Local loopback HTTP/IPC server and device/client authentication
- Durable SQLite queue persistence
- Concrete physical device adapters (pending D02 brand/model/protocol decisions)
- Physical hardware acceptance testing
