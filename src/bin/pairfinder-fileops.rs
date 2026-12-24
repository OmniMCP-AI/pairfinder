//! Draft adapter for direct, user-selected local file operations.

#[cfg(not(unix))]
use pairfinder_core::copy_file;
#[cfg(any(target_os = "macos", target_os = "linux"))]
use pairfinder_core::operation_journal::{
    capture_rename_source, copy_folder_with_cancellation, protect_journal_path, review_rename,
    ManualCopyReview, OperationJournal,
};
#[cfg(unix)]
use pairfinder_core::{copy_file_with_progress, CopyCancelled, CopyProgress};
use pairfinder_core::{
    create_empty_file, create_folder, move_item, CollisionPolicy, CopyOutcome, CreateOutcome,
    MoveOutcome,
};
#[cfg(unix)]
mod cancel_stdin;
mod local_destination;

use local_destination::mutable_path;
use std::env;
#[cfg(unix)]
use std::ffi::{OsStr, OsString};
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::process::ExitCode;

const USAGE: &str = "pairfinder-fileops create|create-folder --skip|--keep-both DESTINATION
pairfinder-fileops copy|move|rename --skip|--keep-both SOURCE DESTINATION
pairfinder-fileops review-copy SOURCE DESTINATION_FOLDER
pairfinder-fileops copy [--progress] [--cancel-stdin] --reviewed REVIEW --skip|--keep-both SOURCE DESTINATION
pairfinder-fileops --journal DIR create|create-folder --skip|--keep-both DESTINATION
pairfinder-fileops --journal DIR copy|move|rename --skip|--keep-both SOURCE DESTINATION
pairfinder-fileops --journal DIR --batch ID STEP create|create-folder|copy|move|rename ...
pairfinder-fileops --journal DIR review-replace RECOVERY SOURCE DESTINATION
pairfinder-fileops --journal DIR replace-copy RECOVERY SOURCE DESTINATION REVIEW
pairfinder-fileops --protect-journal DIR capture-rename-sources SOURCE ...
pairfinder-fileops --protect-journal DIR review-rename SOURCE DESTINATION ORIGINAL
pairfinder-fileops --journal DIR rename-reviewed SOURCE DESTINATION REVIEW
pairfinder-fileops --journal DIR history
pairfinder-fileops --journal DIR undo ID [[--root-identity IDENTITY_JSON] RECOVERY]
pairfinder-fileops --protect-journal DIR COMMAND ...

On Unix, use copy --cancel-stdin --skip|--keep-both SOURCE DESTINATION
with a dedicated stdin pipe. Writing a byte or closing the pipe requests
cancellation for file and folder copies until publication begins, including
while waiting for the journal lock.
Use copy --progress [--cancel-stdin] --skip|--keep-both SOURCE DESTINATION
to stream staged byte counts for regular files as JSON lines before the outcome.

Draft adapter for direct local operations. Use paths you are authorized to
change and keep protected locations out of the request. A private journal
enables undo for new files and folders, copies of regular files and folders, and same-volume
moves and renames of regular files.";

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
            let (batch_step, command) = match command {
                [batch, id, step, command @ ..] if batch == "--batch" => {
                    let invalid = || io::Error::other("invalid manual batch ID or step");
                    let id = id.to_str().ok_or_else(invalid)?;
                    let step = step
                        .to_str()
                        .and_then(|step| step.parse().ok())
                        .ok_or_else(invalid)?;
                    (Some((id, step)), command)
                }
                _ => (None, command),
            };
            let cancellable_destination = command.split_first().and_then(|(action, tail)| {
                let (tail, _, cancellable) = copy_options(action, tail);
                tail.last().filter(|_| cancellable)
            });
            let journal = if let Some(destination) = cancellable_destination {
                match OperationJournal::open_with_cancellation(
                    &path,
                    Some(&cancel_stdin::requested),
                ) {
                    Ok(journal) => journal,
                    Err(error) => return write_copy(Err(error), PathBuf::from(destination)),
                }
            } else {
                OperationJournal::open(&path)?
            };
            if let Some((id, step)) = batch_step {
                let journal = journal.with_batch_step(id, step)?;
                return operation(command, Some(JournalMode::Record(&journal)));
            }
            return journal_operation(command, &journal);
        }
        if flag == "--protect-journal" {
            let path = std::path::absolute(path)?;
            return protected_operation(command, &path);
        }
    }
    operation(
        &args,
        #[cfg(any(target_os = "macos", target_os = "linux"))]
        None,
    )
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
fn protected_operation(args: &[std::ffi::OsString], journal: &Path) -> io::Result<()> {
    use serde_json::json;
    match args {
        [action, sources @ ..]
            if action == "capture-rename-sources" && (1..=32).contains(&sources.len()) =>
        {
            let stamps = sources
                .iter()
                .map(|source| capture_rename_source(journal, &mutable_path(Path::new(source))?))
                .collect::<io::Result<Vec<_>>>()?;
            writeln!(io::stdout(), "{}", json!(stamps))
        }
        [action, source, destination, original] if action == "review-rename" => {
            let source = mutable_path(Path::new(source))?;
            let destination = mutable_path(Path::new(destination))?;
            let original = original
                .to_str()
                .ok_or_else(|| io::Error::other("Invalid original file state."))?;
            let review = review_rename(journal, &source, &destination, original)?;
            writeln!(
                io::stdout(),
                "{}",
                json!({
                    "review": review,
                    "sourceBytes": source.as_os_str().as_encoded_bytes(),
                    "destinationBytes": destination.as_os_str().as_encoded_bytes(),
                })
            )
        }
        _ => operation(args, Some(JournalMode::Protect(journal))),
    }
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
fn journal_operation(args: &[std::ffi::OsString], journal: &OperationJournal) -> io::Result<()> {
    use pairfinder_core::recovery::{Recovery, RecoveryIdentity};
    use serde_json::json;
    let recovery_path = |root: &std::ffi::OsStr| {
        let root = mutable_path(Path::new(root))?;
        journal.protect(&root)?;
        Ok::<_, io::Error>(root)
    };
    let open_recovery = |root: &std::ffi::OsStr| Recovery::open(recovery_path(root)?);
    match args {
        [action, source, destination, review] if action == "rename-reviewed" => {
            let source = mutable_path(Path::new(source))?;
            let destination = mutable_path(Path::new(destination))?;
            let review = review
                .to_str()
                .ok_or_else(|| io::Error::other("Invalid rename approval."))?;
            match journal.rename_reviewed(&source, &destination, review)? {
                MoveOutcome::Moved(path) => write_outcome("moved", path),
                MoveOutcome::Skipped(path) => write_outcome("skipped", path),
            }
        }
        [action, root, source, destination] if action == "review-replace" => {
            let recovery_path = recovery_path(root)?;
            let recovery = Recovery::open(&recovery_path)?;
            let source = mutable_path(Path::new(source))?;
            let destination = mutable_path(Path::new(destination))?;
            let review = journal.review_replacement(&source, &destination, &recovery)?;
            writeln!(
                io::stdout(),
                "{}",
                json!({
                    "review": review,
                    "sourceBytes": source.as_os_str().as_encoded_bytes(),
                    "destinationBytes": destination.as_os_str().as_encoded_bytes(),
                    "recoveryBytes": recovery_path.as_os_str().as_encoded_bytes(),
                })
            )
        }
        [action, root, source, destination, review] if action == "replace-copy" => {
            let recovery = open_recovery(root)?;
            let source = mutable_path(Path::new(source))?;
            let destination = mutable_path(Path::new(destination))?;
            let review = review
                .to_str()
                .ok_or_else(|| io::Error::other("invalid replacement review"))?;
            let path = journal.replace_copy(&source, &destination, &recovery, review)?;
            write_outcome("replaced", path)
        }
        [action] if action == "history" => {
            let items: Vec<_> = journal
                .items()?
                .iter()
                .map(|item| {
                    json!({
                        "id": item.id,
                        "batch": item.batch,
                        "source": item.source.as_deref().map(Path::to_string_lossy),
                        "destination": item.destination.as_deref().map(Path::to_string_lossy),
                        "recovery_root": item.recovery_root.as_deref().map(Path::to_string_lossy),
                        "requires_recovery": item.requires_recovery,
                        "replacement": item.replacement,
                        "original_recovery_id": item.original_recovery_id,
                        "replacement_recovery_id": item.replacement_recovery_id,
                        "status": item.status,
                        "error": item.error,
                    })
                })
                .collect();
            writeln!(io::stdout(), "{}", json!(items))
        }
        [action, id, recovery @ ..] if action == "undo" => {
            let id = id
                .to_str()
                .ok_or_else(|| io::Error::other("invalid operation ID"))?;
            let authorize = |path: &Path| {
                if mutable_path(path)? == path {
                    return Ok(());
                }
                Err(io::Error::other(
                    "recorded path now resolves to a different location",
                ))
            };
            let recovery = match recovery {
                [] => None,
                [root] => Some(open_recovery(root)?),
                [flag, identity, root] if flag == "--root-identity" => {
                    let identity =
                        serde_json::from_slice::<RecoveryIdentity>(identity.as_encoded_bytes())
                            .map_err(|_| {
                                io::Error::new(
                                    io::ErrorKind::InvalidInput,
                                    "invalid Recovery folder identity",
                                )
                            })?;
                    let recovery = open_recovery(root)?;
                    recovery.verify_identity(&identity)?;
                    Some(recovery)
                }
                _ => return Err(io::Error::new(io::ErrorKind::InvalidInput, USAGE)),
            };
            let path = match recovery {
                Some(recovery) => journal.undo_with_recovery(id, &recovery, authorize)?,
                None => journal.undo(id, authorize)?,
            };
            write_outcome("undone", path)
        }
        _ => operation(args, Some(JournalMode::Record(journal))),
    }
}

#[cfg(unix)]
fn copy_options<'a>(action: &OsStr, mut tail: &'a [OsString]) -> (&'a [OsString], bool, bool) {
    if action != "copy" {
        return (tail, false, false);
    }
    let progress = tail.first().is_some_and(|arg| arg == "--progress");
    if progress {
        tail = &tail[1..];
    }
    let cancel_stdin = tail.first().is_some_and(|arg| arg == "--cancel-stdin");
    if cancel_stdin {
        tail = &tail[1..];
    }
    (tail, progress, cancel_stdin)
}

fn operation(
    args: &[std::ffi::OsString],
    #[cfg(any(target_os = "macos", target_os = "linux"))] journal: Option<JournalMode<'_>>,
) -> io::Result<()> {
    let invalid = || io::Error::new(io::ErrorKind::InvalidInput, USAGE);
    let [action, tail @ ..] = args else {
        return Err(invalid());
    };
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    if action == "review-copy" {
        let [source, destination_folder] = tail else {
            return Err(invalid());
        };
        let review = ManualCopyReview::capture(Path::new(source), Path::new(destination_folder))?;
        let token = serde_json::to_string(&review)?;
        return writeln!(io::stdout(), "{}", serde_json::to_string(&token)?);
    }
    #[cfg(unix)]
    let (tail, report_progress, cancel_stdin) = copy_options(action, tail);
    #[cfg(unix)]
    let cancelled = cancel_stdin.then_some(&cancel_stdin::requested as &dyn Fn() -> bool);
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    let (tail, review) = match tail {
        [flag, review, tail @ ..] if action == "copy" && flag == "--reviewed" => {
            let invalid_review = || io::Error::other("Invalid copy review. Open a new review.");
            let review = serde_json::from_str::<ManualCopyReview>(
                review.to_str().ok_or_else(invalid_review)?,
            )
            .map_err(|_| invalid_review())?;
            (tail, Some(review))
        }
        _ => (tail, None),
    };
    let [policy, paths @ ..] = tail else {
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
        (Some("create" | "create-folder"), [destination]) => {
            let destination = validate(Path::new(destination))?;
            let folder = action == "create-folder";
            let unrecorded_create = || {
                warn();
                if folder {
                    create_folder(&destination, policy)
                } else {
                    create_empty_file(&destination, policy)
                }
            };
            #[cfg(any(target_os = "macos", target_os = "linux"))]
            let outcome = match journal {
                Some(JournalMode::Record(journal)) if folder => {
                    journal.create_folder(&destination, policy)?
                }
                Some(JournalMode::Record(journal)) => {
                    journal.create_empty_file(&destination, policy)?
                }
                _ => unrecorded_create()?,
            };
            #[cfg(not(any(target_os = "macos", target_os = "linux")))]
            let outcome = unrecorded_create()?;
            match outcome {
                CreateOutcome::Created(path) => ("created", path),
                CreateOutcome::Skipped(path) => ("skipped", path),
            }
        }
        (Some("copy"), [source, destination]) => {
            let destination = validate(Path::new(destination))?;
            #[cfg(unix)]
            let report = copy_progress_reporter();
            #[cfg(unix)]
            let progress = report_progress.then_some(&report as &CopyProgress<'_>);
            #[cfg(any(target_os = "macos", target_os = "linux"))]
            if let Some(review) = review {
                let source = std::path::absolute(source)?;
                let journal = match journal {
                    Some(JournalMode::Record(journal)) => Some(journal),
                    Some(JournalMode::Protect(root)) => {
                        protect_journal_path(root, &source)?;
                        None
                    }
                    None => None,
                };
                if journal.is_none() {
                    warn();
                }
                return write_copy(
                    review.copy(journal, &source, &destination, policy, cancelled, progress),
                    destination,
                );
            }
            #[cfg(any(target_os = "macos", target_os = "linux"))]
            if std::fs::symlink_metadata(source)?.is_dir() {
                let source = validate(Path::new(source))?;
                let outcome = match journal {
                    Some(JournalMode::Record(journal)) => journal.copy_folder_with_cancellation(
                        &source,
                        &destination,
                        policy,
                        cancelled,
                    ),
                    _ => {
                        warn();
                        copy_folder_with_cancellation(&source, &destination, policy, cancelled)
                    }
                };
                return write_copy(outcome, destination);
            }
            let unrecorded_copy = || {
                #[cfg(any(target_os = "macos", target_os = "linux"))]
                if let Some(JournalMode::Protect(root)) = journal {
                    protect_journal_path(root, &std::path::absolute(source)?)?;
                }
                warn();
                #[cfg(unix)]
                return copy_file_with_progress(source, &destination, policy, cancelled, progress);
                #[cfg(not(unix))]
                copy_file(source, &destination, policy)
            };
            #[cfg(any(target_os = "macos", target_os = "linux"))]
            let outcome = match journal {
                Some(JournalMode::Record(journal)) => journal.copy_file_with_progress(
                    &std::path::absolute(source)?,
                    &destination,
                    policy,
                    cancelled,
                    progress,
                ),
                _ => unrecorded_copy(),
            };
            #[cfg(not(any(target_os = "macos", target_os = "linux")))]
            let outcome = unrecorded_copy();
            return write_copy(outcome, destination);
        }
        (Some("move" | "rename"), [source, destination]) => {
            let source = validate(Path::new(source))?;
            let destination = validate(Path::new(destination))?;
            #[cfg(any(target_os = "macos", target_os = "linux"))]
            if let Some(JournalMode::Record(journal)) = journal {
                let kind = std::fs::symlink_metadata(&source)?.file_type();
                if kind.is_file() {
                    return write_move(journal.move_file(&source, &destination, policy)?);
                }
                if kind.is_dir() {
                    return write_move(journal.move_folder(&source, &destination, policy)?);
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

#[cfg(unix)]
fn copy_progress_reporter() -> impl Fn(u64, u64) -> io::Result<()> {
    use std::{
        cell::Cell,
        time::{Duration, Instant},
    };
    let last = Cell::new(None::<(u64, Instant)>);
    move |copied, total| {
        let now = Instant::now();
        if let Some((previous, when)) = last.get() {
            if copied <= previous
                || (previous != 0
                    && copied != total
                    && now.duration_since(when) < Duration::from_millis(150))
            {
                return Ok(());
            }
        }
        let mut stdout = io::stdout().lock();
        writeln!(
            stdout,
            "{}",
            serde_json::json!({ "bytesCopied": copied, "totalBytes": total })
        )?;
        stdout.flush()?;
        last.set(Some((copied, now)));
        Ok(())
    }
}

fn write_copy(outcome: io::Result<CopyOutcome>, _destination: PathBuf) -> io::Result<()> {
    match outcome {
        Ok(CopyOutcome::Copied(path)) => write_outcome("copied", path),
        Ok(CopyOutcome::Skipped(path)) => write_outcome("skipped", path),
        #[cfg(unix)]
        Err(error)
            if error
                .get_ref()
                .is_some_and(|error| error.is::<CopyCancelled>()) =>
        {
            write_outcome("cancelled", _destination)
        }
        Err(error) => Err(error),
    }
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
