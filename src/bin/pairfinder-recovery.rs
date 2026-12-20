#[cfg(any(target_os = "macos", target_os = "linux"))]
use pairfinder_core::recovery::{AmbiguousOutcome, Recovery, RecoveryStatus};
#[cfg(any(target_os = "macos", target_os = "linux"))]
use serde_json::{json, Value};
#[cfg(any(target_os = "macos", target_os = "linux"))]
use std::io::{self, Write};
#[cfg(any(target_os = "macos", target_os = "linux"))]
use std::os::unix::ffi::OsStrExt;
#[cfg(any(target_os = "macos", target_os = "linux"))]
use std::path::Path;
#[cfg(any(target_os = "macos", target_os = "linux"))]
mod local_destination;

#[cfg(any(target_os = "macos", target_os = "linux"))]
const USAGE: &str = "Usage:
  pairfinder-recovery ROOT move SOURCE
  pairfinder-recovery ROOT move-reviewed SOURCE IDENTITY_JSON
  pairfinder-recovery ROOT list
  pairfinder-recovery ROOT restore ID DESTINATION

ROOT, SOURCE and DESTINATION must be absolute paths.
Choose an existing private ROOT on the same volume as the item.
Pass --protect PATH before ROOT to exclude protected locations.";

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
fn run(mut args: &[std::ffi::OsString]) -> io::Result<()> {
    use pairfinder_core::operation_journal::protect_journal_path;
    let mut protected = Vec::new();
    while let [flag, path, rest @ ..] = args {
        if flag != "--protect" {
            break;
        }
        protected.push(std::path::absolute(path)?);
        args = rest;
    }
    let validate = |requested: &std::ffi::OsStr| {
        let path = Path::new(requested);
        if !path.is_absolute() {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "path must be absolute",
            ));
        }
        let physical = local_destination::mutable_path(path)?;
        for location in &protected {
            protect_journal_path(location, path)?;
            protect_journal_path(location, &physical)?;
        }
        Ok(())
    };
    let result = match args {
        [root, action, source] if action == "move" => {
            validate(root)?;
            validate(source)?;
            let id = Recovery::open(root)?.move_item(source)?;
            json!({ "id": id })
        }
        [root, action, source, identity] if action == "move-reviewed" => {
            validate(root)?;
            validate(source)?;
            let identity =
                serde_json::from_slice(identity.as_os_str().as_bytes()).map_err(|_| {
                    io::Error::new(io::ErrorKind::InvalidInput, "invalid reviewed identity")
                })?;
            let id = Recovery::open(root)?.move_reviewed_item(source, identity)?;
            json!({ "id": id })
        }
        [root, action] if action == "list" => {
            validate(root)?;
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
            validate(root)?;
            validate(destination)?;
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
