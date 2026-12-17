#![forbid(unsafe_code)]
#![cfg_attr(
    not(test),
    deny(clippy::unwrap_used, clippy::expect_used, clippy::panic)
)]

use std::fmt;
use std::fs::{self, Permissions};
use std::io::{self, Read, Write};
use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use hardware_bridge::{ConnectionState, DeviceKind, PROTOCOL_VERSION};

/// Default maximum request size in bytes.
pub const DEFAULT_MAX_REQUEST_BYTES: usize = 256;

/// Default read/write timeout for client connections.
pub const DEFAULT_IO_TIMEOUT: Duration = Duration::from_secs(2);

/// Configuration for the local Unix-domain socket hardware service.
#[derive(Debug, Clone)]
pub struct ServiceConfig {
    pub socket_path: PathBuf,
    pub io_timeout: Duration,
    pub max_request_bytes: usize,
}

impl ServiceConfig {
    pub fn new(socket_path: PathBuf) -> Self {
        Self {
            socket_path,
            io_timeout: DEFAULT_IO_TIMEOUT,
            max_request_bytes: DEFAULT_MAX_REQUEST_BYTES,
        }
    }
}

/// Configured logical device readiness entry.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct DeviceStatus {
    pub kind: DeviceKind,
    pub state: ConnectionState,
}

impl DeviceStatus {
    pub fn default_configured() -> [Self; 3] {
        [
            Self {
                kind: DeviceKind::Scanner,
                state: ConnectionState::Disconnected,
            },
            Self {
                kind: DeviceKind::Scale,
                state: ConnectionState::Disconnected,
            },
            Self {
                kind: DeviceKind::Printer,
                state: ConnectionState::Disconnected,
            },
        ]
    }
}

#[derive(Debug)]
pub enum ServiceError {
    InvalidPath(&'static str),
    InsecureParent(&'static str),
    SocketAlreadyExists,
    Io(io::Error),
}

impl fmt::Display for ServiceError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidPath(msg) => write!(f, "invalid socket path: {msg}"),
            Self::InsecureParent(msg) => write!(f, "insecure parent directory: {msg}"),
            Self::SocketAlreadyExists => write!(f, "refusing to overwrite existing socket path"),
            Self::Io(err) => write!(f, "I/O error: {err}"),
        }
    }
}

impl std::error::Error for ServiceError {}

impl From<io::Error> for ServiceError {
    fn from(err: io::Error) -> Self {
        Self::Io(err)
    }
}

fn current_uid() -> Result<u32, ServiceError> {
    let meta = fs::metadata("/proc/self")?;
    Ok(meta.uid())
}

/// Validates the preexisting parent directory (mode 0700, same OS user, not a symlink)
/// and refuses any preexisting socket/path or symlink before binding with mode 0600.
pub fn validate_and_bind(socket_path: &Path) -> Result<UnixListener, ServiceError> {
    let parent = socket_path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .ok_or(ServiceError::InvalidPath("missing parent directory"))?;

    let parent_meta = fs::symlink_metadata(parent)?;
    if parent_meta.file_type().is_symlink() {
        return Err(ServiceError::InsecureParent(
            "parent directory is a symlink",
        ));
    }
    if !parent_meta.is_dir() {
        return Err(ServiceError::InsecureParent("parent is not a directory"));
    }

    let uid = current_uid()?;
    if parent_meta.uid() != uid {
        return Err(ServiceError::InsecureParent(
            "parent directory is not owned by current user",
        ));
    }

    let mode = parent_meta.mode() & 0o777;
    if mode != 0o700 {
        return Err(ServiceError::InsecureParent(
            "parent directory must have mode 0700",
        ));
    }

    match fs::symlink_metadata(socket_path) {
        Ok(_) => return Err(ServiceError::SocketAlreadyExists),
        Err(err) if err.kind() == io::ErrorKind::NotFound => {}
        Err(err) => return Err(ServiceError::Io(err)),
    }

    let listener = UnixListener::bind(socket_path)?;
    fs::set_permissions(socket_path, Permissions::from_mode(0o600))?;
    Ok(listener)
}

/// Handles a single client connection with bounded request bytes and I/O timeouts.
pub fn handle_connection(
    stream: UnixStream,
    config: &ServiceConfig,
    devices: &[DeviceStatus],
) -> Result<(), ServiceError> {
    if config.max_request_bytes == 0
        || config.max_request_bytes > 4096
        || config.io_timeout.is_zero()
        || config.io_timeout > Duration::from_secs(5)
        || devices.len() > 3
    {
        return Err(ServiceError::Io(io::Error::new(
            io::ErrorKind::InvalidInput,
            "invalid service configuration",
        )));
    }
    let mut stream = stream;
    stream.set_write_timeout(Some(config.io_timeout))?;
    let deadline = Instant::now() + config.io_timeout;
    let mut bytes = Vec::with_capacity(config.max_request_bytes);
    loop {
        let remaining = deadline.saturating_duration_since(Instant::now());
        if remaining.is_zero() {
            let _ = stream.write_all(b"ERR TIMEOUT\n");
            return Err(ServiceError::Io(io::Error::new(
                io::ErrorKind::TimedOut,
                "request deadline",
            )));
        }
        stream.set_read_timeout(Some(remaining))?;
        let mut byte = [0u8; 1];
        match stream.read(&mut byte) {
            Ok(0) if bytes.is_empty() => return Ok(()),
            Ok(0) => {
                stream.write_all(b"ERR INVALID_REQUEST\n")?;
                return Ok(());
            }
            Ok(_) => {
                bytes.push(byte[0]);
                if bytes.len() > config.max_request_bytes {
                    stream.write_all(b"ERR PAYLOAD_TOO_LARGE\n")?;
                    return Ok(());
                }
                if byte[0] == b'\n' {
                    break;
                }
            }
            Err(err)
                if err.kind() == io::ErrorKind::WouldBlock
                    || err.kind() == io::ErrorKind::TimedOut =>
            {
                let _ = stream.write_all(b"ERR TIMEOUT\n");
                return Err(ServiceError::Io(err));
            }
            Err(err) if err.kind() == io::ErrorKind::Interrupted => continue,
            Err(err) => return Err(ServiceError::Io(err)),
        }
    }
    let Ok(line) = std::str::from_utf8(&bytes) else {
        stream.write_all(b"ERR INVALID_REQUEST\n")?;
        return Ok(());
    };
    if !line.is_ascii()
        || line
            .as_bytes()
            .iter()
            .any(|b| b.is_ascii_control() && !matches!(b, b'\r' | b'\n'))
    {
        stream.write_all(b"ERR INVALID_REQUEST\n")?;
        return Ok(());
    }
    let response = process_request(line, devices);
    stream.write_all(response.as_bytes())?;
    Ok(())
}

fn process_request(raw: &str, devices: &[DeviceStatus]) -> String {
    let trimmed = raw.trim_end_matches(['\r', '\n']);
    let mut parts = trimmed.split_whitespace();
    let (Some(op), Some(ver_str), None) = (parts.next(), parts.next(), parts.next()) else {
        return "ERR INVALID_REQUEST\n".to_string();
    };

    let Ok(version) = ver_str.parse::<u16>() else {
        return "ERR INVALID_REQUEST\n".to_string();
    };

    if version != PROTOCOL_VERSION {
        return format!("ERR VERSION_MISMATCH expected={PROTOCOL_VERSION}\n");
    }

    match op {
        "HANDSHAKE" => format!("OK {PROTOCOL_VERSION} SERVICE=hardware-service\n"),
        "READINESS" => {
            let mut entries = Vec::with_capacity(devices.len());
            for dev in devices {
                entries.push(format!("{}:{}", kind_str(dev.kind), state_str(dev.state)));
            }
            format!(
                "OK {PROTOCOL_VERSION} STATE=Disconnected DEVICES={}\n",
                entries.join(",")
            )
        }
        _ => "ERR INVALID_REQUEST\n".to_string(),
    }
}

fn kind_str(kind: DeviceKind) -> &'static str {
    match kind {
        DeviceKind::Scanner => "scanner",
        DeviceKind::Scale => "scale",
        DeviceKind::Printer => "printer",
    }
}

fn state_str(state: ConnectionState) -> &'static str {
    match state {
        ConnectionState::Disconnected => "Disconnected",
        ConnectionState::Connecting => "Connecting",
        ConnectionState::Ready => "Ready",
        ConnectionState::Faulted => "Faulted",
    }
}
