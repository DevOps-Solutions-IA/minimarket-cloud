use std::fs::{self, Permissions};
use std::io::{BufRead, BufReader, Write};
use std::os::unix::fs::{symlink, MetadataExt, PermissionsExt};
use std::os::unix::net::UnixStream;
use std::path::PathBuf;
use std::thread;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use hardware_bridge::{ConnectionState, PROTOCOL_VERSION};
use hardware_service::{
    handle_connection, validate_and_bind, DeviceStatus, ServiceConfig, ServiceError,
};

struct TempDir {
    path: PathBuf,
}

impl TempDir {
    fn new(name: &str, mode: u32) -> Self {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let path =
            std::env::temp_dir().join(format!("hw_svc_{name}_{}_{nanos}", std::process::id()));
        fs::create_dir_all(&path).unwrap();
        fs::set_permissions(&path, Permissions::from_mode(mode)).unwrap();
        Self { path }
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.path);
    }
}

fn send_request(socket_path: &std::path::Path, req: &[u8]) -> String {
    let mut stream = UnixStream::connect(socket_path).unwrap();
    stream.write_all(req).unwrap();
    let mut reader = BufReader::new(stream);
    let mut resp = String::new();
    reader.read_line(&mut resp).unwrap();
    resp
}

#[test]
fn handshake_and_readiness_report_disconnected_devices() {
    let dir = TempDir::new("handshake", 0o700);
    let sock_path = dir.path.join("hw.sock");
    let listener = validate_and_bind(&sock_path).unwrap();

    let meta = fs::symlink_metadata(&sock_path).unwrap();
    assert_eq!(meta.mode() & 0o777, 0o600);

    let config = ServiceConfig::new(sock_path.clone());
    let devices = DeviceStatus::default_configured();
    assert!(devices
        .iter()
        .all(|d| d.state == ConnectionState::Disconnected));

    let handle = thread::spawn(move || {
        for _ in 0..2 {
            let (stream, _) = listener.accept().unwrap();
            handle_connection(stream, &config, &devices).unwrap();
        }
    });

    let hello_resp = send_request(
        &sock_path,
        format!("HANDSHAKE {PROTOCOL_VERSION}\n").as_bytes(),
    );
    assert_eq!(
        hello_resp,
        format!("OK {PROTOCOL_VERSION} SERVICE=hardware-service\n")
    );

    let ready_resp = send_request(
        &sock_path,
        format!("READINESS {PROTOCOL_VERSION}\n").as_bytes(),
    );
    assert_eq!(
        ready_resp,
        format!(
            "OK {PROTOCOL_VERSION} STATE=Disconnected DEVICES=scanner:Disconnected,scale:Disconnected,printer:Disconnected\n"
        )
    );
    assert!(!ready_resp.contains("Ready"));

    handle.join().unwrap();
}

#[test]
fn rejects_invalid_version_mismatched_and_oversized_requests() {
    let dir = TempDir::new("invalid", 0o700);
    let sock_path = dir.path.join("hw.sock");
    let listener = validate_and_bind(&sock_path).unwrap();

    let mut config = ServiceConfig::new(sock_path.clone());
    config.max_request_bytes = 32;
    let devices = DeviceStatus::default_configured();

    let handle = thread::spawn(move || {
        for _ in 0..4 {
            let (stream, _) = listener.accept().unwrap();
            handle_connection(stream, &config, &devices).unwrap();
        }
    });

    assert_eq!(send_request(&sock_path, b"BAD\n"), "ERR INVALID_REQUEST\n");
    assert_eq!(
        send_request(&sock_path, b"UNKNOWN 1\n"),
        "ERR INVALID_REQUEST\n"
    );
    assert_eq!(
        send_request(&sock_path, b"HANDSHAKE 999\n"),
        format!("ERR VERSION_MISMATCH expected={PROTOCOL_VERSION}\n")
    );

    let oversized = format!("HANDSHAKE {} {}\n", PROTOCOL_VERSION, "A".repeat(40));
    assert_eq!(
        send_request(&sock_path, oversized.as_bytes()),
        "ERR PAYLOAD_TOO_LARGE\n"
    );

    handle.join().unwrap();
}

#[test]
fn times_out_silent_client() {
    let dir = TempDir::new("timeout", 0o700);
    let sock_path = dir.path.join("hw.sock");
    let listener = validate_and_bind(&sock_path).unwrap();

    let mut config = ServiceConfig::new(sock_path.clone());
    config.io_timeout = Duration::from_millis(50);
    let devices = DeviceStatus::default_configured();

    let handle = thread::spawn(move || {
        let (stream, _) = listener.accept().unwrap();
        handle_connection(stream, &config, &devices)
    });

    let stream = UnixStream::connect(&sock_path).unwrap();
    let mut reader = BufReader::new(stream);
    let mut resp = String::new();
    reader.read_line(&mut resp).unwrap();
    assert_eq!(resp, "ERR TIMEOUT\n");

    let res = handle.join().unwrap();
    assert!(matches!(res, Err(ServiceError::Io(_))));
}

#[test]
fn refuses_insecure_parent_symlink_and_existing_socket() {
    // 1. Insecure parent mode (0755 instead of 0700)
    let bad_dir = TempDir::new("bad_mode", 0o755);
    let bad_sock = bad_dir.path.join("hw.sock");
    assert!(matches!(
        validate_and_bind(&bad_sock),
        Err(ServiceError::InsecureParent(_))
    ));

    // 2. Symlink parent
    let real_dir = TempDir::new("real_parent", 0o700);
    let link_parent = bad_dir.path.join("sym_parent");
    symlink(&real_dir.path, &link_parent).unwrap();
    let sym_sock = link_parent.join("hw.sock");
    assert!(matches!(
        validate_and_bind(&sym_sock),
        Err(ServiceError::InsecureParent(_))
    ));

    // 3. Preexisting socket/path
    let existing_path = real_dir.path.join("existing.sock");
    fs::write(&existing_path, b"occupied").unwrap();
    assert!(matches!(
        validate_and_bind(&existing_path),
        Err(ServiceError::SocketAlreadyExists)
    ));
}

#[test]
fn rejects_incomplete_eof_and_non_utf8() {
    use std::net::Shutdown;
    let dir = TempDir::new("incomplete", 0o700);
    let sock = dir.path.join("hw.sock");
    let listener = validate_and_bind(&sock).unwrap();
    let config = ServiceConfig::new(sock.clone());
    let handle = thread::spawn(move || {
        for _ in 0..2 {
            let (s, _) = listener.accept().unwrap();
            handle_connection(s, &config, &DeviceStatus::default_configured()).unwrap();
        }
    });
    let mut s = UnixStream::connect(&sock).unwrap();
    s.write_all(b"HANDSHAKE 1").unwrap();
    s.shutdown(Shutdown::Write).unwrap();
    let mut response = String::new();
    BufReader::new(s).read_line(&mut response).unwrap();
    assert_eq!(response, "ERR INVALID_REQUEST\n");
    assert_eq!(
        send_request(&sock, b"HANDSHAKE \xff\n"),
        "ERR INVALID_REQUEST\n"
    );
    handle.join().unwrap();
}
#[test]
fn absolute_deadline_rejects_trickle_input() {
    let dir = TempDir::new("trickle", 0o700);
    let sock = dir.path.join("hw.sock");
    let listener = validate_and_bind(&sock).unwrap();
    let mut config = ServiceConfig::new(sock.clone());
    config.io_timeout = Duration::from_millis(150);
    let handle = thread::spawn(move || {
        let (s, _) = listener.accept().unwrap();
        handle_connection(s, &config, &DeviceStatus::default_configured())
    });
    let s = UnixStream::connect(&sock).unwrap();
    let mut writer = s.try_clone().unwrap();
    let trickle = thread::spawn(move || {
        for _ in 0..12 {
            if writer.write_all(b"H").is_err() {
                break;
            }
            thread::sleep(Duration::from_millis(30));
        }
    });
    s.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
    let mut response = String::new();
    BufReader::new(s).read_line(&mut response).unwrap();
    assert_eq!(response, "ERR TIMEOUT\n");
    assert!(handle.join().unwrap().is_err());
    trickle.join().unwrap();
}
#[test]
fn actual_binary_serves_private_socket() {
    use std::process::{Command, Stdio};
    let dir = TempDir::new("binary", 0o700);
    let sock = dir.path.join("hw.sock");
    let mut child = Command::new(env!("CARGO_BIN_EXE_hardware-service"))
        .arg(&sock)
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();
    let result = std::panic::catch_unwind(|| {
        for _ in 0..100 {
            if sock.exists() {
                break;
            }
            thread::sleep(Duration::from_millis(10));
        }
        assert_eq!(
            send_request(&sock, format!("HANDSHAKE {PROTOCOL_VERSION}\n").as_bytes()),
            format!("OK {PROTOCOL_VERSION} SERVICE=hardware-service\n")
        );
        assert!(
            send_request(&sock, format!("READINESS {PROTOCOL_VERSION}\n").as_bytes())
                .contains("STATE=Disconnected")
        );
    });
    let _ = child.kill();
    let _ = child.wait();
    result.unwrap();
}
