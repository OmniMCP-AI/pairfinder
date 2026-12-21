use std::io;

fn main() {
    if let Err(error) = run() {
        eprintln!("{error}");
        std::process::exit(1);
    }
}

#[cfg(unix)]
fn run() -> io::Result<()> {
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    use pairfinder_core::cleaning_plan;
    use pairfinder_core::spring_cleaning::{review_folder, ReviewOptions};
    use std::io::Write;
    use std::path::PathBuf;

    let invalid = || {
        io::Error::new(io::ErrorKind::InvalidInput,
        "expected: pairfinder-cleaning folder [--purpose-storage directory] [--exclude relative-path] [--drafts-with-customers]")
    };
    let mut args = std::env::args_os().skip(1);
    let root = PathBuf::from(args.next().ok_or_else(invalid)?);
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    {
        match root.to_str() {
            Some("--history") => {
                let journal = PathBuf::from(args.next().ok_or_else(invalid)?);
                if args.next().is_some() {
                    return Err(invalid());
                }
                return print_json(&cleaning_plan::history(&journal)?);
            }
            Some("--undo") => {
                let journal = PathBuf::from(args.next().ok_or_else(invalid)?);
                let id = args
                    .next()
                    .and_then(|arg| arg.into_string().ok())
                    .ok_or_else(invalid)?;
                if args.next().is_some() {
                    return Err(invalid());
                }
                return print_json(&cleaning_plan::undo(&journal, &id)?);
            }
            Some("--restore-as") => {
                let journal = PathBuf::from(args.next().ok_or_else(invalid)?);
                let utf8 = |arg: Option<std::ffi::OsString>| {
                    arg.and_then(|arg| arg.into_string().ok())
                        .ok_or_else(invalid)
                };
                let id = utf8(args.next())?;
                let step = utf8(args.next())?.parse::<usize>().map_err(|_| invalid())?;
                let name = utf8(args.next())?;
                if args.next().is_some() {
                    return Err(invalid());
                }
                return print_json(&cleaning_plan::restore_as(&journal, &id, step, name)?);
            }
            _ => {}
        }
    }
    let mut native_journal = None::<PathBuf>;
    let mut purpose_storage = None::<PathBuf>;
    let mut options = ReviewOptions::default();
    while let Some(flag) = args.next() {
        match flag.to_str() {
            Some("--purpose-storage") => {
                purpose_storage = Some(args.next().ok_or_else(invalid)?.into());
            }
            Some("--exclude") => options
                .exclusions
                .push(args.next().ok_or_else(invalid)?.into()),
            Some("--drafts-with-customers") => options.drafts_with_customers = true,
            #[cfg(any(target_os = "macos", target_os = "linux"))]
            Some("--native-review") if native_journal.is_none() => {
                native_journal = Some(args.next().ok_or_else(invalid)?.into());
            }
            _ => return Err(invalid()),
        }
    }
    let root = if native_journal.is_some() {
        if !root.is_absolute() || root.symlink_metadata()?.file_type().is_symlink() {
            return Err(invalid());
        }
        root.canonicalize()?
    } else {
        root
    };
    let mut purpose_error = None;
    match read_folder_memory(&root, purpose_storage.as_deref()) {
        Ok(Some(memory)) => {
            options.purpose = memory.purpose;
            options.protected_draft_folders = memory.protected_draft_folders;
        }
        Ok(None) => {}
        Err(error) => purpose_error = Some(error.to_string()),
    }
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    let reviewed_memory = (
        options.purpose.clone(),
        options.protected_draft_folders.clone(),
    );
    let mut review = review_folder(&root, options)?;
    review.purpose_error = purpose_error;
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    if let Some(journal) = native_journal {
        #[derive(serde::Serialize)]
        struct Preview {
            #[serde(flatten)]
            report: pairfinder_core::spring_cleaning::Review,
            plan: cleaning_plan::Plan,
        }
        let mut plan = cleaning_plan::Plan::for_review(&root, &review, &journal);
        if review.purpose_error.is_some() && plan.unavailable.is_none() {
            plan.moves.clear();
            plan.tags.clear();
            plan.unavailable = Some("Changes require access to saved folder memory.".into());
        }
        let preview = Preview {
            report: review,
            plan,
        };
        print_json(&preview)?;
        if preview.plan.unavailable.is_none() {
            return finish_review(preview.plan, &journal, || {
                let current_memory = read_folder_memory(&root, purpose_storage.as_deref())?
                    .map(|memory| (memory.purpose, memory.protected_draft_folders))
                    .unwrap_or_default();
                if current_memory != reviewed_memory {
                    return Err(io::Error::other(
                        "The folder purpose or a saved principle changed. Review the folder again before applying changes.",
                    ));
                }
                Ok(())
            });
        }
        return Ok(());
    }
    let mut output = io::stdout().lock();
    serde_json::to_writer(&mut output, &review).map_err(io::Error::other)?;
    writeln!(output)
}

#[cfg(unix)]
fn read_folder_memory(
    root: &std::path::Path,
    storage: Option<&std::path::Path>,
) -> io::Result<Option<pairfinder_core::folder_purpose::FolderMemory>> {
    use pairfinder_core::folder_purpose::PurposeStore;

    let Some(storage) = storage else {
        return Ok(None);
    };
    match PurposeStore::open(storage) {
        Ok(store) => store.memory(root).map(Some),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error),
    }
}

#[cfg(not(unix))]
fn run() -> io::Result<()> {
    Err(io::Error::new(
        io::ErrorKind::Unsupported,
        "Spring Cleaning is unavailable on this platform.",
    ))
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
fn print_json(value: &impl serde::Serialize) -> io::Result<()> {
    use std::io::Write;
    let mut output = io::stdout().lock();
    serde_json::to_writer(&mut output, value).map_err(io::Error::other)?;
    writeln!(output)?;
    output.flush()
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
fn finish_review(
    plan: pairfinder_core::cleaning_plan::Plan,
    journal: &std::path::Path,
    check_folder_memory: impl Fn() -> io::Result<()>,
) -> io::Result<()> {
    use pairfinder_core::cleaning_plan::{ProposedMove, ReviewedRenames};
    use std::time::{Duration, Instant};
    let deadline = Instant::now() + Duration::from_secs(5 * 60);
    let stdin = io::stdin().lock();
    let finish_moves = |revised: ReviewedRenames| {
        #[derive(serde::Serialize)]
        struct MovePreview<'a> {
            id: &'a str,
            proposed_moves: &'a [ProposedMove],
            proposed_folders: &'a [Vec<String>],
        }
        print_json(&MovePreview {
            id: revised.id(),
            proposed_moves: revised.proposed(),
            proposed_folders: revised.proposed_folders(),
        })?;
        match read_request(&stdin, deadline, false)? {
            Some(ReviewRequest::ApproveRenames {
                selected,
                destinations,
                folders,
                review_id,
            }) => {
                check_folder_memory()?;
                print_json(&revised.apply_with_folders(
                    &review_id,
                    &selected,
                    &destinations,
                    &folders,
                    journal,
                )?)
            }
            None => Ok(()),
            _ => Err(invalid_approval()),
        }
    };
    match read_request(&stdin, deadline, true)? {
        Some(ReviewRequest::Approve { selected }) => {
            check_folder_memory()?;
            print_json(&plan.apply(selected, journal)?)
        }
        Some(ReviewRequest::Rename { rename }) => {
            let revised = plan.review_rename(rename.id, rename.filename, journal)?;
            #[derive(serde::Serialize)]
            struct RenamePreview<'a> {
                id: &'a str,
                proposed: &'a pairfinder_core::cleaning_plan::ProposedMove,
            }
            print_json(&RenamePreview {
                id: revised.id(),
                proposed: revised.proposed(),
            })?;
            match read_request(&stdin, deadline, false)? {
                Some(ReviewRequest::ApproveRename {
                    selected,
                    destination,
                    review_id,
                }) => {
                    check_folder_memory()?;
                    print_json(&revised.apply(&review_id, &selected, &destination, journal)?)
                }
                None => Ok(()),
                _ => Err(invalid_approval()),
            }
        }
        Some(ReviewRequest::Renames { renames }) => finish_moves(
            plan.review_renames(
                renames
                    .into_iter()
                    .map(|rename| (rename.id, rename.filename))
                    .collect(),
                journal,
            )?,
        ),
        Some(ReviewRequest::Moves { moves, folders }) => finish_moves(
            plan.review_changes(
                moves
                    .into_iter()
                    .map(|step| (step.id, step.destination))
                    .collect(),
                folders,
                journal,
            )?,
        ),
        None => Ok(()),
        _ => Err(invalid_approval()),
    }
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
#[derive(serde::Deserialize)]
#[serde(untagged, deny_unknown_fields)]
enum ReviewRequest {
    Rename {
        rename: Rename,
    },
    Renames {
        renames: Vec<Rename>,
    },
    Moves {
        moves: Vec<MoveDestination>,
        #[serde(default)]
        folders: Vec<Vec<String>>,
    },
    ApproveRenames {
        selected: Vec<usize>,
        destinations: Vec<Vec<String>>,
        #[serde(default)]
        folders: Vec<Vec<String>>,
        review_id: String,
    },
    ApproveRename {
        selected: Vec<usize>,
        destination: Vec<String>,
        review_id: String,
    },
    Approve {
        selected: Vec<usize>,
    },
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct Rename {
    id: usize,
    filename: String,
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct MoveDestination {
    id: usize,
    destination: Vec<String>,
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
fn invalid_approval() -> io::Error {
    io::Error::other("Invalid Spring Cleaning approval.")
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
fn read_request(
    stdin: &io::StdinLock<'_>,
    deadline: std::time::Instant,
    allow_revision: bool,
) -> io::Result<Option<ReviewRequest>> {
    use std::time::Instant;
    let mut bytes = Vec::new();
    loop {
        let remaining = deadline
            .saturating_duration_since(Instant::now())
            .as_millis();
        if remaining == 0 {
            return Ok(None);
        }
        let mut descriptor = libc::pollfd {
            fd: libc::STDIN_FILENO,
            events: libc::POLLIN,
            revents: 0,
        };
        let polled = unsafe { libc::poll(&mut descriptor, 1, remaining as i32) };
        if polled < 0 {
            let error = io::Error::last_os_error();
            if error.kind() == io::ErrorKind::Interrupted {
                continue;
            }
            return Err(error);
        }
        if polled == 0 {
            return Ok(None);
        }
        let mut buffer = [0; 4096];
        // Poll and read the same unbuffered stream. StdinLock's Read implementation
        // can prefetch bytes that the next poll would never see.
        let count = match rustix::io::read(stdin, &mut buffer[..]) {
            Ok(count) => count,
            Err(rustix::io::Errno::INTR) => continue,
            Err(error) => return Err(error.into()),
        };
        if count == 0 {
            break;
        }
        bytes.extend_from_slice(&buffer[..count]);
        // Bound the request even when it carries up to 100 multi-component paths.
        if bytes.len() > 1024 * 1024 {
            return Err(invalid_approval());
        }
        // A revised proposal is read-only and leaves stdin open. Approval
        // still requires EOF so trailing edits cannot become part of a batch.
        if allow_revision && bytes.ends_with(b"\n") && Instant::now() < deadline {
            if let Ok(
                request @ (ReviewRequest::Rename { .. }
                | ReviewRequest::Renames { .. }
                | ReviewRequest::Moves { .. }),
            ) = serde_json::from_slice(&bytes)
            {
                return Ok(Some(request));
            }
        }
    }
    if bytes.is_empty() || Instant::now() >= deadline {
        return Ok(None);
    }
    match serde_json::from_slice(&bytes)? {
        request @ (ReviewRequest::Approve { .. }
        | ReviewRequest::ApproveRename { .. }
        | ReviewRequest::ApproveRenames { .. }) => Ok(Some(request)),
        ReviewRequest::Rename { .. }
        | ReviewRequest::Renames { .. }
        | ReviewRequest::Moves { .. } => Err(invalid_approval()),
    }
}
