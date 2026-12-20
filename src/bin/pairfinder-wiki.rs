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
  pairfinder-wiki preview TOPIC SOURCE.md [SOURCE.md ...]
  pairfinder-wiki publish VAULT NOTE.md TOPIC SOURCE.md [SOURCE.md ...]
  pairfinder-wiki refresh VAULT NOTE.md [--save-as REVISION.md] TOPIC SOURCE.md [SOURCE.md ...]";
    let invalid = || io::Error::new(io::ErrorKind::InvalidInput, USAGE);
    let mut args = std::env::args_os().skip(1).peekable();
    let command = args.next().ok_or_else(invalid)?;
    let (destination, revision) = match command.to_str() {
        Some("--help" | "-h") => return writeln!(io::stdout().lock(), "{USAGE}"),
        Some("preview") => (None, None),
        Some("publish" | "refresh") => {
            let vault = PathBuf::from(args.next().ok_or_else(invalid)?);
            let name = note_name(args.next().ok_or_else(invalid)?)?;
            let destination = local_destination::mutable_path(&vault.join(name))?;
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
    let topic = args
        .next()
        .and_then(|value| value.into_string().ok())
        .ok_or_else(invalid)?;
    let sources = args.map(PathBuf::from).collect::<Vec<_>>();
    let mut stdout = io::stdout().lock();
    if let Some(destination) = destination {
        if command == "refresh" {
            let report = source_wiki::refresh(&topic, &sources, &destination, revision.as_deref())?;
            stdout.write_all(report.as_bytes())
        } else {
            source_wiki::publish(&topic, &sources, &destination)?;
            writeln!(stdout, "Created {}", destination.display())
        }
    } else {
        let page = source_wiki::preview(&topic, &sources)?;
        stdout.write_all(page.as_bytes())
    }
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
