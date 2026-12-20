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
    use pairfinder_core::folder_purpose::PurposeStore;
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
            _ => {}
        }
    }
    let mut native_journal = None::<PathBuf>;
    let mut options = ReviewOptions::default();
    let mut purpose_error = None;
    while let Some(flag) = args.next() {
        match flag.to_str() {
            Some("--purpose-storage") => {
                let path = args.next().ok_or_else(invalid)?;
                match PurposeStore::open(path).and_then(|store| store.get(&root)) {
                    Ok(purpose) => options.purpose = purpose,
                    Err(error) if error.kind() == io::ErrorKind::NotFound => {}
                    Err(error) => purpose_error = Some(error.to_string()),
                }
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
        let plan = cleaning_plan::Plan::for_review(&root, &review, &journal);
        let preview = Preview {
            report: review,
            plan,
        };
        print_json(&preview)?;
        if !preview.plan.moves.is_empty() {
            if let Some(selected) = read_approval()? {
                return print_json(&preview.plan.apply(selected, &journal)?);
            }
        }
        return Ok(());
    }
    let mut output = io::stdout().lock();
    serde_json::to_writer(&mut output, &review).map_err(io::Error::other)?;
    writeln!(output)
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
fn read_approval() -> io::Result<Option<Vec<usize>>> {
    use std::io::Read;
    use std::time::{Duration, Instant};

    #[derive(serde::Deserialize)]
    #[serde(deny_unknown_fields)]
    struct Approval {
        selected: Vec<usize>,
    }

    let stdin = io::stdin();
    let mut stdin = stdin.lock();
    let deadline = Instant::now() + Duration::from_secs(5 * 60);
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
        let count = stdin.read(&mut buffer)?;
        if count == 0 {
            break;
        }
        bytes.extend_from_slice(&buffer[..count]);
        if bytes.len() > buffer.len() {
            return Err(io::Error::other("Invalid Spring Cleaning approval."));
        }
    }
    if bytes.is_empty() || Instant::now() >= deadline {
        return Ok(None);
    }
    let approval: Approval = serde_json::from_slice(&bytes)?;
    Ok(Some(approval.selected))
}
