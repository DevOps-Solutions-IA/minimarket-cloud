# hardware-service (B13 partial)

Minimal local Linux Unix-domain socket service for `hardware-bridge` protocol version handshake and device readiness reporting.

## Trust Boundary & Security Model

- **Local same-OS-user boundary**: Binds a Unix-domain socket inside a preexisting private directory owned by the current OS user with mode `0700`, and sets the socket permissions to `0600`.
- **Refuses unsafe paths**: Rejects symlinked parent directories, non-`0700` parent directories, and preexisting socket/file paths.
- **Bounded requests & timeouts**: Enforces a maximum request size (`256` bytes by default) and read/write I/O timeouts (`2` seconds by default), rejecting malformed or version-mismatched requests.
- **No arbitrary commands or device access**: Only `HANDSHAKE <version>` and `READINESS <version>` are supported; no shell execution, arbitrary paths, or raw device access.

## Scope & Limitations (B13 Partial)

- **No cross-user or remote browser authentication**: Designed strictly for local same-OS-user IPC; not exposed to public networks or remote browsers.
- **No real physical driver or hardware acceptance**: Reports configured devices as `Disconnected` (`hardware_bridge::ConnectionState::Disconnected`) rather than claiming physical hardware is available.

## Verification

```bash
cargo fmt --check
cargo clippy --locked --offline --all-targets -- -D warnings
cargo test --locked --offline
```

## Executable and request deadline

Run the binary with an absolute socket pathname in an existing owner-only directory under trusted ancestors. No automatic removal/overwrite of a stale socket; its lifecycle must be handled by the authorized local operator. The executable reports three logical disconnected devices and never opens device files. The request read deadline is total, not renewed per byte, and a complete newline-terminated ASCII frame is required. Local same-user IPC only; production daemon supervision, shutdown/restart policy, Windows support, browser authentication and physical adapters remain unaccepted.
