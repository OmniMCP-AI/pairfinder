#[cfg(any(target_os = "macos", target_os = "linux"))]
mod cancel_stdin;
#[cfg(any(target_os = "macos", target_os = "linux"))]
mod local_destination;

#[cfg(any(target_os = "macos", target_os = "linux"))]
fn main() {
    use pairfinder_core::operation_journal::protect_journal_path;
    use pairfinder_core::recovery::{AmbiguousOutcome, Recovery};
    use pairfinder_core::{archive, CollisionPolicy, CopyCancelled};
    use std::ffi::OsString;
    use std::io::{self, Write};
    use std::path::{Path, PathBuf};

    const USAGE: &str = "Usage:
  pairfinder-archive preview SOURCE_FOLDER ARCHIVE_FOLDER CATALOG_FOLDER NAME...
  pairfinder-archive create SOURCE_FOLDER ARCHIVE_FOLDER CATALOG_FOLDER APPROVAL NAME...
  pairfinder-archive preview-file SOURCE_FOLDER ARCHIVE_FOLDER CATALOG_FOLDER PATH REVIEW_JSON
  pairfinder-archive create-file SOURCE_FOLDER ARCHIVE_FOLDER CATALOG_FOLDER APPROVAL PATH REVIEW_JSON
  pairfinder-archive review-retirement CATALOG_FOLDER VERSION ITEM
  pairfinder-archive retire RECOVERY_FOLDER RETIREMENT_JSON [PROTECTED_PATH...]
  pairfinder-archive search CATALOG_FOLDER QUERY
  pairfinder-archive restore CATALOG_FOLDER VERSION ITEM DESTINATION_FOLDER NAME skip|keep-both

Folder paths must be absolute and already exist. Select immediate children of SOURCE_FOLDER.
For preview-file and create-file, PATH is the relative file path from Spring Cleaning and
REVIEW_JSON contains its root_identity, preview_stamp and size.
Copy the approval string from the reviewed preview. Retire requires the receipt from create or
review-retirement and separate approval of the original and the private same-volume Recovery folder.
Choose a catalog folder that stays available when the archive is disconnected.
ITEM is a relative path from search results.
Prefix create, create-file, retire or restore with --cancel-stdin to use a
dedicated pipe. A stop byte or closing the pipe requests cancellation before
publication or the move to Recovery.";

    fn writable(path: &OsString) -> io::Result<PathBuf> {
        let canonical = Path::new(path).canonicalize()?;
        local_destination::mutable_path(&canonical)
    }

    fn selection(names: &[OsString]) -> Vec<PathBuf> {
        names.iter().map(PathBuf::from).collect()
    }

    fn string(value: &OsString) -> io::Result<&str> {
        value
            .to_str()
            .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "Expected UTF-8."))
    }

    fn receipt(archive: archive::Archive) -> io::Result<serde_json::Value> {
        let mut report = serde_json::to_value(&archive)?;
        if let Some(retirement) = archive.retirement {
            add_retirement(&mut report, &retirement)?;
        }
        Ok(report)
    }

    fn add_retirement(
        report: &mut serde_json::Value,
        retirement: &archive::Retirement,
    ) -> io::Result<()> {
        report["retirement_original"] = serde_json::to_value(retirement.original()?)?;
        report["retirement"] = serde_json::to_value(serde_json::to_string(retirement)?)?;
        Ok(())
    }

    fn run(
        args: &[OsString],
        cancelled: Option<&dyn Fn() -> bool>,
    ) -> io::Result<serde_json::Value> {
        if cancelled.is_some_and(|check| check()) {
            return Err(io::Error::new(io::ErrorKind::Interrupted, CopyCancelled));
        }
        Ok(match args {
            [action, source, destination, catalog, names @ ..] if action == "preview" => {
                writable(destination)?;
                writable(catalog)?;
                serde_json::to_value(archive::preview(
                    Path::new(source),
                    Path::new(destination),
                    Path::new(catalog),
                    &selection(names),
                )?)?
            }
            [action, source, destination, catalog, approval, names @ ..] if action == "create" => {
                writable(destination)?;
                writable(catalog)?;
                receipt(archive::create_with_cancellation(
                    Path::new(source),
                    Path::new(destination),
                    Path::new(catalog),
                    string(approval)?,
                    &selection(names),
                    cancelled,
                )?)?
            }
            [action, source, destination, catalog, path, reviewed] if action == "preview-file" => {
                writable(destination)?;
                writable(catalog)?;
                serde_json::to_value(archive::preview_reviewed_file(
                    Path::new(source),
                    Path::new(destination),
                    Path::new(catalog),
                    Path::new(path),
                    &serde_json::from_str(string(reviewed)?)?,
                )?)?
            }
            [action, source, destination, catalog, approval, path, reviewed]
                if action == "create-file" =>
            {
                writable(destination)?;
                writable(catalog)?;
                receipt(archive::create_reviewed_file_with_cancellation(
                    Path::new(source),
                    Path::new(destination),
                    Path::new(catalog),
                    string(approval)?,
                    Path::new(path),
                    &serde_json::from_str(string(reviewed)?)?,
                    cancelled,
                )?)?
            }
            [action, recovery, approval, protected @ ..] if action == "retire" => {
                let approval: archive::Retirement = serde_json::from_str(string(approval)?)?;
                let original = approval.original()?;
                local_destination::mutable_path(&original)?;
                writable(recovery)?;
                for location in protected {
                    protect_journal_path(Path::new(location), &original)?;
                    protect_journal_path(Path::new(location), Path::new(recovery))?;
                }
                let id =
                    approval.retire_with_cancellation(&Recovery::open(recovery)?, cancelled)?;
                serde_json::json!({ "id": id })
            }
            [action, catalog, id, item] if action == "review-retirement" => {
                let retirement =
                    archive::review_retirement(Path::new(catalog), string(id)?, Path::new(item))?;
                let mut report = serde_json::json!({ "package": retirement.package() });
                add_retirement(&mut report, &retirement)?;
                report
            }
            [action, catalog, query] if action == "search" => {
                serde_json::to_value(archive::search(Path::new(catalog), string(query)?)?)?
            }
            [action, catalog, id, item, destination, name, conflict] if action == "restore" => {
                writable(destination)?;
                let policy = match string(conflict)? {
                    "skip" => CollisionPolicy::Skip,
                    "keep-both" => CollisionPolicy::KeepBoth,
                    _ => {
                        return Err(io::Error::new(
                            io::ErrorKind::InvalidInput,
                            "Choose skip or keep-both.",
                        ))
                    }
                };
                serde_json::to_value(archive::restore_with_cancellation(
                    Path::new(catalog),
                    string(id)?,
                    Path::new(item),
                    Path::new(destination),
                    Path::new(name),
                    policy,
                    cancelled,
                )?)?
            }
            _ => return Err(io::Error::new(io::ErrorKind::InvalidInput, USAGE)),
        })
    }

    let args: Vec<_> = std::env::args_os().skip(1).collect();
    if args == ["--help"] {
        println!("{USAGE}");
        return;
    }
    let report = match args.as_slice() {
        [flag, command, ..]
            if flag == "--cancel-stdin"
                && matches!(
                    command.to_str(),
                    Some("create" | "create-file" | "retire" | "restore")
                ) =>
        {
            run(&args[1..], Some(&cancel_stdin::requested))
        }
        _ => run(&args, None),
    };
    let report = report.or_else(|error| {
        if error
            .get_ref()
            .is_some_and(|cause| cause.is::<CopyCancelled>())
        {
            Ok(serde_json::json!({"status": "cancelled"}))
        } else {
            Err(error)
        }
    });
    let result = report.and_then(|report| {
        let mut output = io::stdout().lock();
        serde_json::to_writer(&mut output, &report)?;
        writeln!(output)
    });
    if let Err(error) = result {
        eprintln!("{error}");
        let ambiguous = error
            .get_ref()
            .is_some_and(|cause| cause.is::<AmbiguousOutcome>());
        std::process::exit(if ambiguous { 2 } else { 1 });
    }
}

#[cfg(not(any(target_os = "macos", target_os = "linux")))]
fn main() {
    eprintln!("Cold Storage requires macOS or Linux.");
    std::process::exit(1);
}
