#[cfg(unix)]
use std::io::{self, Write};
#[cfg(unix)]
use std::os::unix::ffi::OsStrExt;
#[cfg(unix)]
use std::process::ExitCode;

#[cfg(unix)]
fn main() -> ExitCode {
    match list() {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("{error}");
            ExitCode::FAILURE
        }
    }
}

#[cfg(unix)]
fn list() -> io::Result<()> {
    let path = std::env::args_os()
        .nth(1)
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "directory path required"))?;
    let stdout = io::stdout();
    let mut out = io::BufWriter::new(stdout.lock());
    let mut count = 0usize;
    let mut metadata_failures = 0usize;
    let mut first_failure = None;
    let listing = pairfinder_core::visit_directory(path, |entry| {
        let directory = entry.metadata.and_then(|metadata| match metadata.kind {
            pairfinder_core::EntryKind::Directory => Ok(true),
            pairfinder_core::EntryKind::Symlink => {
                std::fs::metadata(&entry.path).map(|target| target.is_dir())
            }
            _ => Ok(false),
        });
        let directory = match directory {
            Ok(directory) => directory,
            Err(error) => {
                metadata_failures += 1;
                first_failure.get_or_insert_with(|| (entry.path.clone(), error));
                false
            }
        };
        out.write_all(if directory { b"d" } else { b"f" })?;
        out.write_all(entry.path.as_os_str().as_bytes())?;
        out.write_all(&[0])?;
        count += 1;
        if count == 1 || count % 128 == 0 {
            out.flush()?;
        }
        Ok(())
    });
    listing.and(out.flush())?;
    if let Some((path, error)) = first_failure {
        return Err(io::Error::other(format!(
            "Unable to read metadata for {metadata_failures} entries. First failure at {}: {error}",
            path.display()
        )));
    }
    Ok(())
}

#[cfg(not(unix))]
fn main() {
    eprintln!("The macOS listing adapter requires Unix paths.");
    std::process::exit(1);
}
