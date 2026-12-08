use std::env;
use std::io;
use std::process::ExitCode;

use specio_core::protocol::types::{CORE_VERSION, PROTOCOL_VERSION};
use tracing_subscriber::EnvFilter;

fn parse_args() -> Result<(Option<String>, bool), String> {
    let mut args = env::args().skip(1);
    let mut log_level: Option<String> = None;
    let mut show_version = false;

    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--version" | "-V" => {
                show_version = true;
            }
            "--log-level" => {
                let level = args
                    .next()
                    .ok_or_else(|| "--log-level requires a value".to_string())?;
                log_level = Some(level);
            }
            other if other.starts_with("--log-level=") => {
                log_level = Some(other.trim_start_matches("--log-level=").to_string());
            }
            "--help" | "-h" => {
                eprintln!(
                    "specio-core {CORE_VERSION} (protocol v{PROTOCOL_VERSION})\n\
                     Persistent MessagePack-RPC data engine for Specio.nvim.\n\n\
                     Options:\n\
                       --log-level <trace|debug|info|warn|error>  Diagnostic verbosity (stderr)\n\
                       --version, -V                              Print version and exit\n\
                       --help, -h                                 Print help to stderr and exit"
                );
                std::process::exit(0);
            }
            unknown => {
                return Err(format!("unknown argument: {unknown}"));
            }
        }
    }

    Ok((log_level, show_version))
}

fn init_tracing(log_level: Option<&str>) {
    let default_level = log_level.unwrap_or("warn");
    let filter =
        EnvFilter::try_from_default_env().unwrap_or_else(|_| EnvFilter::new(default_level));

    // Strictly write diagnostics to stderr so stdout remains clean for MessagePack-RPC.
    let _ = tracing_subscriber::fmt()
        .with_writer(io::stderr)
        .with_env_filter(filter)
        .with_ansi(false)
        .with_target(false)
        .try_init();
}

#[tokio::main]
async fn main() -> ExitCode {
    let (log_level, show_version) = match parse_args() {
        Ok(parsed) => parsed,
        Err(msg) => {
            eprintln!("specio-core: {msg}");
            return ExitCode::from(2);
        }
    };

    if show_version {
        println!("specio-core {CORE_VERSION} (protocol v{PROTOCOL_VERSION})");
        return ExitCode::SUCCESS;
    }

    init_tracing(log_level.as_deref());

    if let Err(err) = specio_core::protocol::serve_stdio().await {
        tracing::error!(error = %err, "specio-core terminated with error");
        return ExitCode::FAILURE;
    }

    ExitCode::SUCCESS
}
