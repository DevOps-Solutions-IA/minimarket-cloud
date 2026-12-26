#![forbid(unsafe_code)]
use hardware_service::{handle_connection, validate_and_bind, DeviceStatus, ServiceConfig};
use std::{env, path::PathBuf, process::ExitCode};
fn main() -> ExitCode {
    let mut args = env::args_os().skip(1);
    let Some(path) = args.next().map(PathBuf::from) else {
        eprintln!("usage: hardware-service /absolute/private/socket");
        return ExitCode::FAILURE;
    };
    if args.next().is_some() || !path.is_absolute() {
        eprintln!("invalid socket argument");
        return ExitCode::FAILURE;
    }
    let listener = match validate_and_bind(&path) {
        Ok(v) => v,
        Err(_) => {
            eprintln!("hardware service bind refused");
            return ExitCode::FAILURE;
        }
    };
    let config = ServiceConfig::new(path);
    let devices = DeviceStatus::default_configured();
    for result in listener.incoming() {
        match result {
            Ok(stream) => {
                if handle_connection(stream, &config, &devices).is_err() {
                    eprintln!("hardware request rejected");
                }
            }
            Err(err) if err.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(_) => {
                eprintln!("hardware accept failed");
                return ExitCode::FAILURE;
            }
        }
    }
    ExitCode::SUCCESS
}
