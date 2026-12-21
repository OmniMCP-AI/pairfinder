#[cfg(any(target_os = "macos", target_os = "linux"))]
use pairfinder_core::operation_journal::{
    OperationJournal, ReplacementConfirmation, UnconfirmedOperation,
};
#[cfg(any(target_os = "macos", target_os = "linux"))]
use pairfinder_core::recovery::Recovery;
#[cfg(any(target_os = "macos", target_os = "linux"))]
use pairfinder_core::reviewed_copy::{CompletedCopy, CopyConfirmation, ReviewedCopy};
#[cfg(target_os = "macos")]
use pairfinder_core::{
    recheck_saved_pair,
    reviewed_copy::{CopyDirection, SavedCopyPair},
};
use pairfinder_core::{review_directory_copies, CompareOptions, CompareStatus};
#[cfg(any(target_os = "macos", target_os = "linux"))]
mod cancel_stdin;
#[cfg(any(target_os = "macos", target_os = "linux"))]
mod local_destination;

use serde_json::{json, Value};
use std::env;
use std::ffi::OsStr;
use std::io::{self, Write};
use std::path::{Component, Path, PathBuf};
use std::sync::atomic::AtomicBool;
use std::time::Duration;

const USAGE: &str = "pairfinder-compare LEFT RIGHT [--recursive] [--verify-contents] [--tolerance-seconds SECONDS] [--exclude RELATIVE_PATH]
pairfinder-compare --copy EVIDENCE [--cancel-stdin] [--journal JOURNAL] [--protect PATH]
pairfinder-compare --review-replacement EVIDENCE RECOVERY_FOLDER [--protect PATH]
pairfinder-compare --replace-copy EVIDENCE APPROVAL RECOVERY_FOLDER JOURNAL [--protect PATH]
pairfinder-compare --undo-copy RECEIPT RECOVERY_FOLDER [--protect PATH]
On macOS:
pairfinder-compare --save-pair LEFT RIGHT DIRECTION
pairfinder-compare --recheck-pair SAVED_PAIR [comparison options] [--scheduled-preview]
Add --pair SAVED_PAIR before other options when copying or replacing from a saved pair.
Use --cancel-stdin with a dedicated pipe. A stop byte or a closed pipe requests
cancellation before publication. A published copy still reports its actual outcome.";

fn main() {
    if let Err(error) = run() {
        eprintln!("{error}");
        std::process::exit(1);
    }
}

fn run() -> io::Result<()> {
    let mut args = env::args_os().skip(1);
    let invalid = || io::Error::new(io::ErrorKind::InvalidInput, USAGE);
    let left = args.next().ok_or_else(invalid)?;
    if left == "--help" && args.len() == 0 {
        return writeln!(io::stdout(), "{USAGE}");
    }
    let right = args.next().ok_or_else(invalid)?;
    #[cfg(target_os = "macos")]
    if left == "--save-pair" {
        let other = args.next().ok_or_else(invalid)?;
        let direction = args.next().ok_or_else(invalid)?;
        let direction = match direction.to_str() {
            Some("left_to_right") => CopyDirection::LeftToRight,
            Some("right_to_left") => CopyDirection::RightToLeft,
            _ => return Err(invalid()),
        };
        if args.next().is_some() {
            return Err(invalid());
        }
        return write_output(serde_json::to_value(SavedCopyPair::save(
            Path::new(&right),
            Path::new(&other),
            direction,
        )?)?);
    }
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    if left == "--copy" {
        let evidence: ReviewedCopy = serde_json::from_str(right.to_str().ok_or_else(invalid)?)?;
        let mut args = args.peekable();
        #[cfg(target_os = "macos")]
        let pair = saved_pair_arg(&mut args)?;
        let cancelled = if args.next_if(|flag| flag == "--cancel-stdin").is_some() {
            Some(&cancel_stdin::requested as &dyn Fn() -> bool)
        } else {
            None
        };
        let journal = if args.peek().is_some_and(|flag| flag == "--journal") {
            args.next();
            Some(PathBuf::from(args.next().ok_or_else(invalid)?))
        } else {
            None
        };
        return apply_copy(
            evidence,
            journal.as_deref(),
            &protected_roots(args)?,
            cancelled,
            #[cfg(target_os = "macos")]
            pair.as_ref(),
        );
    }
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    if left == "--review-replacement" || left == "--replace-copy" {
        let evidence: ReviewedCopy = serde_json::from_str(right.to_str().ok_or_else(invalid)?)?;
        let approval = (left == "--replace-copy")
            .then(|| args.next().ok_or_else(invalid))
            .transpose()?;
        let recovery = PathBuf::from(args.next().ok_or_else(invalid)?);
        let applying = approval
            .as_ref()
            .map(|approval| -> io::Result<_> {
                let approval = approval.to_str().ok_or_else(invalid)?;
                let journal = PathBuf::from(args.next().ok_or_else(invalid)?);
                Ok((approval, journal))
            })
            .transpose()?;
        #[cfg(target_os = "macos")]
        let mut args = args.peekable();
        #[cfg(target_os = "macos")]
        let pair = saved_pair_arg(&mut args)?;
        return replacement(
            evidence,
            &recovery,
            applying,
            &protected_roots(args)?,
            #[cfg(target_os = "macos")]
            pair.as_ref(),
        );
    }
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    if left == "--undo-copy" {
        let receipt: CompletedCopy = serde_json::from_str(right.to_str().ok_or_else(invalid)?)?;
        let recovery = PathBuf::from(args.next().ok_or_else(invalid)?);
        return undo_copy(receipt, &recovery, &protected_roots(args)?);
    }
    let mut options = CompareOptions::default();
    #[cfg(target_os = "macos")]
    let mut scheduled_preview = false;
    while let Some(flag) = args.next() {
        match flag.to_str() {
            #[cfg(target_os = "macos")]
            Some("--scheduled-preview") if left == "--recheck-pair" => scheduled_preview = true,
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
    let cancel = AtomicBool::new(false);
    #[cfg(target_os = "macos")]
    let saved = if left == "--recheck-pair" {
        Some(serde_json::from_str::<SavedCopyPair>(
            right.to_str().ok_or_else(invalid)?,
        )?)
    } else {
        None
    };
    #[cfg(target_os = "macos")]
    let result = match &saved {
        Some(pair) => recheck_saved_pair(pair, &options, &cancel)?,
        None => review_directory_copies(&left, &right, &options, &cancel),
    };
    #[cfg(not(target_os = "macos"))]
    let result = review_directory_copies(&left, &right, &options, &cancel);
    let output = json!({
        "complete": result.complete,
        "entries": result.entries.iter().map(|entry| entry_output(
            entry,
            #[cfg(target_os = "macos")]
            saved.as_ref(),
            #[cfg(target_os = "macos")]
            scheduled_preview,
        )).collect::<Vec<Value>>(),
        "errors": result.errors.iter().map(|error| json!({
            "path": display_path(&error.path),
            "side": format!("{:?}", error.side),
            "message": error.error.to_string(),
        })).collect::<Vec<Value>>(),
    });
    #[cfg(target_os = "macos")]
    if let Some(pair) = saved.as_ref().filter(|_| scheduled_preview) {
        pair.check_locations()?;
    }
    write_output(output)
}

fn entry_output(
    entry: &pairfinder_core::CompareEntry,
    #[cfg(target_os = "macos")] saved: Option<&SavedCopyPair>,
    #[cfg(target_os = "macos")] scheduled_preview: bool,
) -> Value {
    let mut output = json!({
        "path": display_path(&entry.path),
        "status": status_label(entry.status),
    });
    #[cfg(target_os = "macos")]
    if let Some(pair) = saved.filter(|_| scheduled_preview) {
        let (left, right) = pair.paths();
        let (source_only, destination) = match pair.direction {
            CopyDirection::LeftToRight => (CompareStatus::UniqueLeft, right),
            CopyDirection::RightToLeft => (CompareStatus::UniqueRight, left),
        };
        if matches!(
            entry.status,
            CompareStatus::Differs
                | CompareStatus::Newer
                | CompareStatus::Older
                | CompareStatus::Unverified
        ) {
            let destination = display_absolute(&destination.join(&entry.path));
            output["copyIssue"] = json!(format!(
                "Destination occupied at {destination}. Both entries are kept."
            ));
        }
        if entry.status != source_only {
            return output;
        }
    }
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    if let Some(candidate) = &entry.reviewed_copy {
        let details = (|| -> io::Result<Value> {
            let copy = candidate
                .as_ref()
                .map_err(|error| io::Error::other(error.to_string()))?;
            copy_details(
                copy,
                #[cfg(target_os = "macos")]
                saved,
                #[cfg(target_os = "macos")]
                scheduled_preview,
            )
        })();
        match details {
            Ok(candidate) => output["copy"] = candidate,
            Err(error) => output["copyIssue"] = json!(error.to_string()),
        }
    }
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    if !entry.reviewed_replacements.is_empty() {
        #[cfg(target_os = "macos")]
        if scheduled_preview {
            return output;
        }
        let replacements: Vec<_> = entry
            .reviewed_replacements
            .iter()
            .filter_map(|copy| {
                copy_details(
                    copy,
                    #[cfg(target_os = "macos")]
                    saved,
                    #[cfg(target_os = "macos")]
                    false,
                )
                .ok()
            })
            .filter(|copy| !copy.is_null())
            .collect();
        if !replacements.is_empty() {
            output["replacements"] = json!(replacements);
        }
    }
    output
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
fn copy_details(
    copy: &ReviewedCopy,
    #[cfg(target_os = "macos")] saved: Option<&SavedCopyPair>,
    #[cfg(target_os = "macos")] scheduled_preview: bool,
) -> io::Result<Value> {
    #[cfg(target_os = "macos")]
    if let Some(pair) = saved {
        if copy.direction != pair.direction {
            return Ok(Value::Null);
        }
        if !pair.contains_copy(copy) {
            return Err(io::Error::other("copy falls outside the saved folder pair"));
        }
    }
    let (source, destination) = copy.paths()?;
    authorize_copy(&source, &destination, &[])?;
    let mut details = json!({
        "direction": copy.direction,
        "source": display_absolute(&source),
        "destination": display_absolute(&destination),
    });
    #[cfg(target_os = "macos")]
    if scheduled_preview {
        return Ok(details);
    }
    details["evidence"] = serde_json::to_string(copy)?.into();
    Ok(details)
}

#[cfg(target_os = "macos")]
fn saved_pair_arg(
    args: &mut std::iter::Peekable<impl Iterator<Item = std::ffi::OsString>>,
) -> io::Result<Option<SavedCopyPair>> {
    if !args.peek().is_some_and(|flag| flag == "--pair") {
        return Ok(None);
    }
    args.next();
    let value = args.next().ok_or_else(|| io::Error::other(USAGE))?;
    Ok(Some(serde_json::from_str(
        value.to_str().ok_or_else(|| io::Error::other(USAGE))?,
    )?))
}

#[cfg(target_os = "macos")]
fn check_saved_copy(pair: &SavedCopyPair, copy: &ReviewedCopy) -> io::Result<()> {
    pair.check_locations()?;
    if !pair.contains_copy(copy) {
        return Err(io::Error::other(
            "copy falls outside the saved folder pair or direction",
        ));
    }
    Ok(())
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
fn protected_roots(mut args: impl Iterator<Item = std::ffi::OsString>) -> io::Result<Vec<PathBuf>> {
    let mut protected = Vec::new();
    let invalid = || io::Error::other("expected --protect PATH");
    while let Some(flag) = args.next() {
        if flag != "--protect" {
            return Err(invalid());
        }
        protected.push(PathBuf::from(args.next().ok_or_else(invalid)?));
    }
    Ok(protected)
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
fn authorize_copy(source: &Path, destination: &Path, protected: &[PathBuf]) -> io::Result<()> {
    for path in [source, destination] {
        authorize_path(path, protected)?;
    }
    Ok(())
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
fn authorize_path(path: &Path, protected: &[PathBuf]) -> io::Result<()> {
    if local_destination::mutable_path(path)? != path {
        return Err(io::Error::other(
            "reviewed path now resolves to a different location",
        ));
    }
    for root in protected {
        pairfinder_core::operation_journal::protect_journal_path(root, path)?;
    }
    Ok(())
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
fn apply_copy(
    copy: ReviewedCopy,
    journal: Option<&Path>,
    protected: &[PathBuf],
    cancelled: Option<&dyn Fn() -> bool>,
    #[cfg(target_os = "macos")] saved: Option<&SavedCopyPair>,
) -> io::Result<()> {
    use pairfinder_core::operation_journal::protect_journal_path;
    use pairfinder_core::{CopyCancelled, CopyOutcome};

    let (source, destination) = copy.paths()?;
    let check_scope = || -> io::Result<()> {
        #[cfg(target_os = "macos")]
        if let Some(pair) = saved {
            check_saved_copy(pair, &copy)?;
        }
        Ok(())
    };
    let stopped = |error: io::Error| {
        write_output(json!({
            "status": "stopped",
            "destination": display_absolute(&destination),
            "message": error.to_string(),
        }))
    };
    if let Err(error) = check_scope() {
        return stopped(error);
    }
    let outcome = (|| -> io::Result<_> {
        authorize_copy(&source, &destination, protected)?;
        if let Some(journal) = journal {
            let journal = local_destination::mutable_path(journal)?;
            authorize_path(&journal, protected)?;
            protect_journal_path(&journal, &source)?;
            protect_journal_path(&journal, &destination)?;
            let journal = OperationJournal::open_with_cancellation(&journal, cancelled)?;
            let outcome =
                copy.apply_recorded_with_cancellation(&journal, check_scope, cancelled)?;
            return match outcome {
                CopyOutcome::Copied(_) => Ok(("copied", None, None)),
                CopyOutcome::Skipped(_) => Err(io::Error::other("destination already exists")),
            };
        }
        match copy.apply_with_cancellation(cancelled)? {
            CopyConfirmation::Copied(receipt) => {
                Ok(("copied", None, Some(serde_json::to_string(&receipt)?)))
            }
            CopyConfirmation::NeedsInspection(error) => {
                Ok(("inspect", Some(error.to_string()), None))
            }
        }
    })();
    let (status, message, undo) = match outcome {
        Ok(result) => result,
        Err(error)
            if error
                .get_ref()
                .is_some_and(|cause| cause.is::<CopyCancelled>()) =>
        {
            (
                "cancelled",
                Some("Stopped before publishing this copy.".into()),
                None,
            )
        }
        Err(error)
            if error
                .get_ref()
                .is_some_and(|cause| cause.is::<UnconfirmedOperation>()) =>
        {
            ("inspect", Some(error.to_string()), None)
        }
        Err(error) => {
            if let Err(scope_error) = check_scope() {
                return stopped(scope_error);
            }
            ("blocked", Some(error.to_string()), None)
        }
    };
    write_output(json!({
        "status": status,
        "destination": display_absolute(&destination),
        "message": message,
        "undo": undo,
    }))
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
fn replacement(
    copy: ReviewedCopy,
    recovery_root: &Path,
    applying: Option<(&str, PathBuf)>,
    protected: &[PathBuf],
    #[cfg(target_os = "macos")] saved: Option<&SavedCopyPair>,
) -> io::Result<()> {
    use pairfinder_core::operation_journal::protect_journal_path;

    let (source, destination) = copy.paths()?;
    let result = (|| {
        #[cfg(target_os = "macos")]
        if let Some(pair) = saved {
            check_saved_copy(pair, &copy)?;
        }
        let recovery_path = local_destination::mutable_path(recovery_root)?;
        authorize_copy(&source, &destination, protected)?;
        authorize_path(&recovery_path, protected)?;
        let recovery = Recovery::open(&recovery_path)?;
        let approval = copy.review_replacement(&recovery)?;
        let Some((confirmed, journal)) = applying else {
            return Ok(json!({
                "status": "ready",
                "approval": approval,
                "source": display_absolute(&source),
                "destination": display_absolute(&destination),
                "recovery": display_absolute(&recovery_path),
            }));
        };
        if confirmed != approval {
            return Err(io::Error::other(
                "the reviewed replacement changed; review it again",
            ));
        }
        let journal = local_destination::mutable_path(&journal)?;
        authorize_path(&journal, protected)?;
        for path in [&source, &destination, &recovery_path] {
            protect_journal_path(&journal, path)?;
        }
        let outcome = OperationJournal::open(&journal)?
            .replace_comparison_copy(&copy, &recovery, confirmed)?;
        let (status, message) = match outcome {
            ReplacementConfirmation::Replaced => ("replaced", None),
            ReplacementConfirmation::NeedsInspection(error) => ("inspect", Some(error.to_string())),
        };
        Ok(json!({
            "status": status,
            "destination": display_absolute(&destination),
            "message": message,
        }))
    })();
    write_output(result.unwrap_or_else(|error: io::Error| {
        json!({
            "status": "blocked",
            "destination": display_absolute(&destination),
            "message": error.to_string(),
        })
    }))
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
fn undo_copy(copy: CompletedCopy, recovery_root: &Path, protected: &[PathBuf]) -> io::Result<()> {
    use pairfinder_core::operation_journal::protect_journal_path;
    use pairfinder_core::recovery::AmbiguousOutcome;

    let destination = copy.path()?;
    let result = (|| {
        let recovery = local_destination::mutable_path(recovery_root)?;
        authorize_copy(&destination, &recovery, protected)?;
        protect_journal_path(&recovery, &destination)?;
        copy.undo(&Recovery::open(&recovery)?)
    })();
    let (status, recovery_id, message) = match result {
        Ok(id) => ("undone", Some(id), None),
        Err(error) => {
            let ambiguous = error
                .get_ref()
                .is_some_and(|cause| cause.is::<AmbiguousOutcome>());
            let status = if ambiguous { "inspect" } else { "undo_blocked" };
            (status, None, Some(error.to_string()))
        }
    };
    write_output(json!({
        "status": status,
        "destination": display_absolute(&destination),
        "message": message,
        "recoveryID": recovery_id,
    }))
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
fn display_absolute(path: &Path) -> String {
    format!("/{}", display_path(path.strip_prefix("/").unwrap_or(path)))
}

fn write_output(output: Value) -> io::Result<()> {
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
