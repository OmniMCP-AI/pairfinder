//! Draft adapter for direct, user-selected local file operations.

use pairfinder_core::{
    copy_file, create_empty_file, move_item, CollisionPolicy, CopyOutcome, CreateOutcome,
    MoveOutcome,
};
use std::env;
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::process::ExitCode;

const USAGE: &str = "pairfinder-fileops create --skip|--keep-both DESTINATION
pairfinder-fileops copy|move|rename --skip|--keep-both SOURCE DESTINATION

Draft adapter for direct local operations. Use paths you are authorized to
change and keep protected locations out of the request. No journal or undo.";

fn main() -> ExitCode {
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("{error}");
            ExitCode::FAILURE
        }
    }
}

fn run() -> io::Result<()> {
    let args: Vec<_> = env::args_os().skip(1).collect();
    if args.len() == 1 && args[0] == "--help" {
        return writeln!(io::stdout(), "{USAGE}");
    }
    let invalid = || io::Error::new(io::ErrorKind::InvalidInput, USAGE);
    let [action, policy, paths @ ..] = args.as_slice() else {
        return Err(invalid());
    };
    let policy = match policy.to_str() {
        Some("--skip") => CollisionPolicy::Skip,
        Some("--keep-both") => CollisionPolicy::KeepBoth,
        _ => return Err(invalid()),
    };
    let warn = || eprintln!("This operation has no undo in PairFinder.");
    let (status, path) = match (action.to_str(), paths) {
        (Some("create"), [destination]) => {
            let destination = mutable_path(Path::new(destination))?;
            warn();
            match create_empty_file(destination, policy)? {
                CreateOutcome::Created(path) => ("created", path),
                CreateOutcome::Skipped(path) => ("skipped", path),
            }
        }
        (Some("copy"), [source, destination]) => {
            let destination = mutable_path(Path::new(destination))?;
            warn();
            match copy_file(source, destination, policy)? {
                CopyOutcome::Copied(path) => ("copied", path),
                CopyOutcome::Skipped(path) => ("skipped", path),
            }
        }
        (Some("move" | "rename"), [source, destination]) => {
            let source = mutable_path(Path::new(source))?;
            let destination = mutable_path(Path::new(destination))?;
            warn();
            match move_item(source, destination, policy)? {
                MoveOutcome::Moved(path) => ("moved", path),
                MoveOutcome::Skipped(path) => ("skipped", path),
            }
        }
        _ => return Err(invalid()),
    };
    let output = match path.to_str() {
        Some(path) => serde_json::json!({ "status": status, "path": path }),
        None => serde_json::json!({
            "status": status,
            "path": path.to_string_lossy(),
            "pathBytes": path.as_os_str().as_encoded_bytes(),
        }),
    };
    writeln!(io::stdout(), "{output}")
}

fn mutable_path(path: &Path) -> io::Result<PathBuf> {
    let leaf = path
        .as_os_str()
        .as_encoded_bytes()
        .rsplit(|byte| *byte == b'/')
        .next();
    let name = match leaf {
        Some(b"" | b"." | b"..") | None => None,
        _ => path.file_name(),
    }
    .ok_or_else(|| {
        io::Error::new(
            io::ErrorKind::InvalidInput,
            "expected a file or folder name",
        )
    })?;
    let parent = path
        .parent()
        .filter(|parent| !parent.as_os_str().is_empty())
        .unwrap_or(Path::new("."))
        .canonicalize()?;
    let destination = parent.join(name);
    let protected = [
        "/System",
        "/Library",
        "/bin",
        "/sbin",
        "/usr",
        "/etc",
        "/private/etc",
        "/dev",
        "/proc",
        "/sys",
    ];
    if parent == Path::new("/")
        || protected
            .iter()
            .any(|root| destination.starts_with(root) || path.starts_with(root))
    {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "system location is protected",
        ));
    }
    Ok(destination)
}
