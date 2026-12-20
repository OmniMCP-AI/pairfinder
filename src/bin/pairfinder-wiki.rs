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
  pairfinder-wiki publish VAULT NOTE.md TOPIC SOURCE.md [SOURCE.md ...]";
    let invalid = || io::Error::new(io::ErrorKind::InvalidInput, USAGE);
    let mut args = std::env::args_os().skip(1);
    let command = args.next().ok_or_else(invalid)?;
    let destination = match command.to_str() {
        Some("--help" | "-h") => return writeln!(io::stdout().lock(), "{USAGE}"),
        Some("preview") => None,
        Some("publish") => {
            let vault = PathBuf::from(args.next().ok_or_else(invalid)?);
            let name = PathBuf::from(args.next().ok_or_else(invalid)?);
            if name.file_name() != Some(name.as_os_str())
                || name
                    .to_str()
                    .is_none_or(|name| name.starts_with('.') || name.chars().any(char::is_control))
            {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidInput,
                    "Choose a single .md filename in the vault root.",
                ));
            }
            Some(local_destination::mutable_path(&vault.join(name))?)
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
        source_wiki::publish(&topic, &sources, &destination)?;
        writeln!(stdout, "Created {}", destination.display())
    } else {
        let page = source_wiki::preview(&topic, &sources)?;
        stdout.write_all(page.as_bytes())
    }
}
