#[cfg(any(target_os = "macos", target_os = "linux"))]
mod local_destination;

#[cfg(any(target_os = "macos", target_os = "linux"))]
fn main() {
    if let Err(error) = run() {
        eprintln!("{error}");
        std::process::exit(1);
    }
}

#[cfg(not(any(target_os = "macos", target_os = "linux")))]
fn main() {
    eprintln!("The wiki CLI is available on macOS and Linux.");
    std::process::exit(1);
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
fn run() -> std::io::Result<()> {
    use pairfinder_core::source_wiki;
    use std::io::{self, Write};
    use std::path::PathBuf;

    const USAGE: &str = "Usage:
  pairfinder-wiki preview TOPIC SOURCE [SOURCE ...]
  pairfinder-wiki [--expect-preview SHA256] publish VAULT NOTE.md TOPIC SOURCE [SOURCE ...]
  pairfinder-wiki [--expect-preview SHA256] refresh VAULT NOTE.md [--save-as REVISION.md] TOPIC SOURCE [SOURCE ...]
  pairfinder-wiki refresh-scope VAULT NOTE.md [--resolved-vault]
  pairfinder-wiki refresh-saved VAULT NOTE.md [--resolved-vault] SOURCE_SCOPE TOPIC";
    let invalid = || io::Error::new(io::ErrorKind::InvalidInput, USAGE);
    let mut args = std::env::args_os().skip(1).peekable();
    let expected_preview = if args.peek().is_some_and(|arg| arg == "--expect-preview") {
        args.next();
        Some(args.next().and_then(digest_argument).ok_or_else(invalid)?)
    } else {
        None
    };
    let command = args.next().ok_or_else(invalid)?;
    let (destination, revision) = match command.to_str() {
        Some("--help" | "-h") => return writeln!(io::stdout().lock(), "{USAGE}"),
        Some("preview") => (None, None),
        Some("publish" | "refresh" | "refresh-scope" | "refresh-saved") => {
            let vault = PathBuf::from(args.next().ok_or_else(invalid)?);
            let name = note_name(args.next().ok_or_else(invalid)?)?;
            let requested = vault.join(name);
            let destination = local_destination::mutable_path(&requested)?;
            let resolved_scope =
                matches!(command.to_str(), Some("refresh-scope" | "refresh-saved"))
                    && args.next_if_eq("--resolved-vault").is_some();
            if resolved_scope && destination != requested {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidInput,
                    "The resolved vault path changed. Choose the vault again.",
                ));
            }
            if command == "refresh-scope" {
                if expected_preview.is_some() || args.next().is_some() {
                    return Err(invalid());
                }
                let report = if resolved_scope {
                    source_wiki::refresh_resolved_scope(&destination)?
                } else {
                    source_wiki::refresh_scope(&destination)?
                };
                return io::stdout().lock().write_all(report.as_bytes());
            }
            if command == "refresh-saved" {
                let scope = args.next().and_then(digest_argument).ok_or_else(invalid)?;
                let topic = args
                    .next()
                    .and_then(|value| value.into_string().ok())
                    .ok_or_else(invalid)?;
                if expected_preview.is_some() || args.next().is_some() {
                    return Err(invalid());
                }
                let report = if resolved_scope {
                    source_wiki::refresh_resolved_saved(&topic, &destination, &scope)?
                } else {
                    source_wiki::refresh_saved(&topic, &destination, &scope)?
                };
                return io::stdout().lock().write_all(report.as_bytes());
            }
            let revision =
                if command == "refresh" && args.peek().is_some_and(|arg| arg == "--save-as") {
                    args.next();
                    Some(destination.with_file_name(note_name(args.next().ok_or_else(invalid)?)?))
                } else {
                    None
                };
            (Some(destination), revision)
        }
        _ => return Err(invalid()),
    };
    if expected_preview.is_some()
        && (destination.is_none() || (command == "refresh" && revision.is_none()))
    {
        return Err(invalid());
    }
    let topic = args
        .next()
        .and_then(|value| value.into_string().ok())
        .ok_or_else(invalid)?;
    let sources = args.map(PathBuf::from).collect::<Vec<_>>();
    let mut stdout = io::stdout().lock();
    if let Some(destination) = destination {
        if command == "refresh" {
            let report = source_wiki::refresh_reviewed(
                &topic,
                &sources,
                &destination,
                revision.as_deref(),
                expected_preview.as_deref(),
            )?;
            stdout.write_all(report.as_bytes())
        } else {
            source_wiki::publish_reviewed(
                &topic,
                &sources,
                &destination,
                expected_preview.as_deref(),
            )?;
            writeln!(stdout, "Created {}", destination.display())
        }
    } else {
        let page = source_wiki::preview(&topic, &sources)?;
        stdout.write_all(page.as_bytes())
    }
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
fn digest_argument(value: std::ffi::OsString) -> Option<String> {
    value.into_string().ok().filter(|digest| {
        digest.len() == 64
            && digest
                .bytes()
                .all(|byte| byte.is_ascii_hexdigit() && !byte.is_ascii_uppercase())
    })
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
fn note_name(value: std::ffi::OsString) -> std::io::Result<std::path::PathBuf> {
    let name = std::path::PathBuf::from(value);
    if name.file_name() != Some(name.as_os_str())
        || name
            .to_str()
            .is_none_or(|name| name.starts_with('.') || name.chars().any(char::is_control))
    {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidInput,
            "Choose a single .md filename in the vault root.",
        ));
    }
    Ok(name)
}
