use pairfinder_core::{compare_directories, CompareOptions, CompareStatus};
use serde_json::{json, Value};
use std::env;
use std::ffi::OsStr;
use std::io::{self, Write};
use std::path::{Component, Path, PathBuf};
use std::sync::atomic::AtomicBool;
use std::time::Duration;

fn main() {
    if let Err(error) = run() {
        eprintln!("{error}");
        std::process::exit(1);
    }
}

fn run() -> io::Result<()> {
    let mut args = env::args_os().skip(1);
    let invalid = || {
        io::Error::new(
            io::ErrorKind::InvalidInput,
            "expected: pairfinder-compare left-folder right-folder [--recursive] [--verify-contents] [--tolerance-seconds seconds] [--exclude relative-path]",
        )
    };
    let left = args.next().ok_or_else(invalid)?;
    let right = args.next().ok_or_else(invalid)?;
    let mut options = CompareOptions::default();
    while let Some(flag) = args.next() {
        match flag.to_str() {
            Some("--recursive") => options.recursive = true,
            Some("--verify-contents") => options.verify_contents = true,
            Some("--exclude") => {
                let path = PathBuf::from(args.next().ok_or_else(invalid)?);
                if path.as_os_str().is_empty()
                    || !path
                        .components()
                        .all(|step| matches!(step, Component::Normal(_)))
                {
                    return Err(io::Error::new(
                        io::ErrorKind::InvalidInput,
                        "an exclusion must be a relative path inside the compared folders",
                    ));
                }
                options.exclusions.push(path);
            }
            Some("--tolerance-seconds") => {
                let seconds = args
                    .next()
                    .and_then(|value| value.to_str()?.parse().ok())
                    .ok_or_else(invalid)?;
                options.timestamp_tolerance = Duration::from_secs(seconds);
            }
            _ => return Err(invalid()),
        }
    }
    let result = compare_directories(left, right, &options, &AtomicBool::new(false));
    let output = json!({
        "complete": result.complete,
        "entries": result.entries.iter().map(|entry| json!({
            "path": display_path(&entry.path),
            "status": status_label(entry.status),
        })).collect::<Vec<Value>>(),
        "errors": result.errors.iter().map(|error| json!({
            "path": display_path(&error.path),
            "side": format!("{:?}", error.side),
            "message": error.error.to_string(),
        })).collect::<Vec<Value>>(),
    });
    let stdout = io::stdout();
    let mut writer = stdout.lock();
    serde_json::to_writer(&mut writer, &output).map_err(io::Error::other)?;
    writeln!(writer)
}

fn display_path(path: &Path) -> String {
    if path.as_os_str().is_empty() {
        return ".".to_owned();
    }
    path.components()
        .map(|component| display_name(component.as_os_str()))
        .collect::<Vec<_>>()
        .join("/")
}

fn display_name(name: &OsStr) -> String {
    match name.to_str() {
        Some(name) => name.to_owned(),
        None => {
            let bytes: String = name
                .as_encoded_bytes()
                .iter()
                .map(|byte| format!("{byte:02x}"))
                .collect();
            format!("[non-UTF-8: {bytes}]")
        }
    }
}

fn status_label(status: CompareStatus) -> &'static str {
    match status {
        CompareStatus::UniqueLeft => "Only on left",
        CompareStatus::UniqueRight => "Only on right",
        CompareStatus::Newer => "Newer on left",
        CompareStatus::Older => "Newer on right",
        CompareStatus::Differs => "Differs",
        CompareStatus::Unverified => "Unverified",
        CompareStatus::VerificationUnsupported => "Verification unavailable",
        CompareStatus::Equal => "Equal",
        CompareStatus::Uninspected => "Not inspected",
        CompareStatus::Scanned => "Inspected",
        CompareStatus::Excluded => "Excluded",
        CompareStatus::Unavailable => "Unavailable",
    }
}
