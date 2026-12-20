#[cfg(any(target_os = "macos", target_os = "linux"))]
use pairfinder_core::recovery::{AmbiguousOutcome, Recovery, RecoveryStatus};
#[cfg(any(target_os = "macos", target_os = "linux"))]
use serde_json::{json, Value};
#[cfg(any(target_os = "macos", target_os = "linux"))]
use std::io::{self, Write};
#[cfg(any(target_os = "macos", target_os = "linux"))]
use std::os::unix::ffi::OsStrExt;

#[cfg(any(target_os = "macos", target_os = "linux"))]
const USAGE: &str = "Usage:
  pairfinder-recovery ROOT move SOURCE
  pairfinder-recovery ROOT list
  pairfinder-recovery ROOT restore ID DESTINATION

ROOT, SOURCE and DESTINATION must be absolute paths.
Choose an existing private ROOT on the same volume as the file.";

#[cfg(any(target_os = "macos", target_os = "linux"))]
fn main() {
    let args: Vec<_> = std::env::args_os().skip(1).collect();
    if args.len() == 1 && args[0] == "--help" {
        println!("{USAGE}");
        return;
    }
    if let Err(error) = run(&args) {
        eprintln!("{error}");
        let ambiguous = error
            .get_ref()
            .is_some_and(|cause| cause.is::<AmbiguousOutcome>());
        std::process::exit(if ambiguous { 2 } else { 1 });
    }
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
fn run(args: &[std::ffi::OsString]) -> io::Result<()> {
    let result = match args {
        [root, action, source] if action == "move" => {
            let id = Recovery::open(root)?.move_file(source)?;
            json!({ "id": id })
        }
        [root, action] if action == "list" => {
            let mut items = Recovery::open(root)?.items()?;
            items.sort_unstable_by(|a, b| a.id.cmp(&b.id));
            let entries: Vec<Value> = items
                .into_iter()
                .map(|item| match item.status {
                    RecoveryStatus::Ready { original_path } => {
                        let mut entry = json!({
                            "id": item.id,
                            "status": "ready",
                            "original_path": original_path.to_string_lossy(),
                        });
                        if original_path.to_str().is_none() {
                            entry["original_path_bytes"] =
                                json!(original_path.as_os_str().as_bytes());
                        }
                        entry
                    }
                    RecoveryStatus::Damaged { error } => json!({
                        "id": item.id,
                        "status": "damaged",
                        "error": error,
                    }),
                })
                .collect();
            json!(entries)
        }
        [root, action, id, destination] if action == "restore" => {
            let id = id.to_str().ok_or_else(|| {
                io::Error::new(io::ErrorKind::InvalidInput, "invalid recovery id")
            })?;
            Recovery::open(root)?.restore(id, destination)?;
            json!({ "id": id })
        }
        _ => return Err(io::Error::new(io::ErrorKind::InvalidInput, USAGE)),
    };
    let mut output = io::stdout().lock();
    serde_json::to_writer(&mut output, &result)?;
    writeln!(output)
}

#[cfg(not(any(target_os = "macos", target_os = "linux")))]
fn main() {
    eprintln!("Safe Delete requires macOS or Linux.");
    std::process::exit(1);
}
