#[cfg(unix)]
use std::io::{self, Write};
#[cfg(unix)]
use std::os::unix::ffi::OsStrExt;

#[cfg(unix)]
fn main() -> io::Result<()> {
    let path = std::env::args_os()
        .nth(1)
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "directory path required"))?;
    let entries = pairfinder_core::list_directory(path)?;
    let stdout = io::stdout();
    let mut out = stdout.lock();
    for entry in entries {
        let directory = std::fs::metadata(&entry.path)
            .map(|m| m.is_dir())
            .unwrap_or(false);
        out.write_all(if directory { b"d" } else { b"f" })?;
        out.write_all(entry.path.as_os_str().as_bytes())?;
        out.write_all(&[0])?;
    }
    Ok(())
}

#[cfg(not(unix))]
fn main() {
    eprintln!("The macOS listing adapter requires Unix paths.");
    std::process::exit(1);
}
