//! Draft adapter for direct, user-selected local file operations.

#[cfg(any(target_os = "macos", target_os = "linux"))]
use pairfinder_core::operation_journal::{protect_journal_path, OperationJournal};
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
pairfinder-fileops --journal DIR move|rename --skip|--keep-both SOURCE DESTINATION
pairfinder-fileops --journal DIR history
pairfinder-fileops --journal DIR undo ID
pairfinder-fileops --protect-journal DIR COMMAND ...

Draft adapter for direct local operations. Use paths you are authorized to
change and keep protected locations out of the request. A private journal
enables undo for same-volume moves and renames of regular files.";

#[cfg(any(target_os = "macos", target_os = "linux"))]
enum JournalMode<'a> {
    Record(&'a OperationJournal),
    Protect(&'a Path),
}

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
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    if let [flag, path, command @ ..] = args.as_slice() {
        if flag == "--journal" {
            let path = mutable_path(Path::new(path))?;
            let journal = OperationJournal::open(&path)?;
            return journal_operation(command, &journal);
        }
        if flag == "--protect-journal" {
            let path = std::path::absolute(path)?;
            return operation(command, Some(JournalMode::Protect(&path)));
        }
    }
    operation(
        &args,
        #[cfg(any(target_os = "macos", target_os = "linux"))]
        None,
    )
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
fn journal_operation(args: &[std::ffi::OsString], journal: &OperationJournal) -> io::Result<()> {
    use serde_json::json;
    match args {
        [action] if action == "history" => {
            let items: Vec<_> = journal
                .items()?
                .iter()
                .map(|item| {
                    json!({
                        "id": item.id,
                        "source": item.source.as_deref().map(Path::to_string_lossy),
                        "destination": item.destination.as_deref().map(Path::to_string_lossy),
                        "status": item.status,
                        "error": item.error,
                    })
                })
                .collect();
            writeln!(io::stdout(), "{}", json!(items))
        }
        [action, id] if action == "undo" => {
            let id = id
                .to_str()
                .ok_or_else(|| io::Error::other("invalid operation ID"))?;
            let path = journal.undo(id, |path| {
                if mutable_path(path)? == path {
                    return Ok(());
                }
                Err(io::Error::other(
                    "recorded path now resolves to a different location",
                ))
            })?;
            write_outcome("undone", path)
        }
        _ => operation(args, Some(JournalMode::Record(journal))),
    }
}

fn operation(
    args: &[std::ffi::OsString],
    #[cfg(any(target_os = "macos", target_os = "linux"))] journal: Option<JournalMode<'_>>,
) -> io::Result<()> {
    let invalid = || io::Error::new(io::ErrorKind::InvalidInput, USAGE);
    let [action, policy, paths @ ..] = args else {
        return Err(invalid());
    };
    let policy = match policy.to_str() {
        Some("--skip") => CollisionPolicy::Skip,
        Some("--keep-both") => CollisionPolicy::KeepBoth,
        _ => return Err(invalid()),
    };
    let validate = |path: &Path| {
        let path = mutable_path(path)?;
        #[cfg(any(target_os = "macos", target_os = "linux"))]
        match &journal {
            Some(JournalMode::Record(journal)) => journal.protect(&path)?,
            Some(JournalMode::Protect(root)) => protect_journal_path(root, &path)?,
            None => {}
        }
        Ok::<_, io::Error>(path)
    };
    let warn = || eprintln!("This operation has no undo in PairFinder.");
    let (status, path) = match (action.to_str(), paths) {
        (Some("create"), [destination]) => {
            let destination = validate(Path::new(destination))?;
            warn();
            match create_empty_file(destination, policy)? {
                CreateOutcome::Created(path) => ("created", path),
                CreateOutcome::Skipped(path) => ("skipped", path),
            }
        }
        (Some("copy"), [source, destination]) => {
            let destination = validate(Path::new(destination))?;
            warn();
            match copy_file(source, destination, policy)? {
                CopyOutcome::Copied(path) => ("copied", path),
                CopyOutcome::Skipped(path) => ("skipped", path),
            }
        }
        (Some("move" | "rename"), [source, destination]) => {
            let source = validate(Path::new(source))?;
            let destination = validate(Path::new(destination))?;
            #[cfg(any(target_os = "macos", target_os = "linux"))]
            if let Some(JournalMode::Record(journal)) = journal {
                if std::fs::symlink_metadata(&source)?.is_file() {
                    return write_move(journal.move_file(&source, &destination, policy)?);
                }
            }
            warn();
            match move_item(source, destination, policy)? {
                MoveOutcome::Moved(path) => ("moved", path),
                MoveOutcome::Skipped(path) => ("skipped", path),
            }
        }
        _ => return Err(invalid()),
    };
    write_outcome(status, path)
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
fn write_move(outcome: MoveOutcome) -> io::Result<()> {
    match outcome {
        MoveOutcome::Moved(path) => write_outcome("moved", path),
        MoveOutcome::Skipped(path) => write_outcome("skipped", path),
    }
}

fn write_outcome(status: &str, path: PathBuf) -> io::Result<()> {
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
