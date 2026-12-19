#[cfg(unix)]
use std::io::{self, Write};
#[cfg(unix)]
use std::os::unix::ffi::OsStrExt;

#[cfg(unix)]
fn main() -> io::Result<()> {
    let path = std::env::args_os()
        .nth(1)
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "directory path required"))?;
    let stdout = io::stdout();
    let mut out = io::BufWriter::new(stdout.lock());
    let mut count = 0usize;
    pairfinder_core::visit_directory(path, |entry| {
        let metadata = entry.metadata?;
        let directory = match metadata.kind {
            pairfinder_core::EntryKind::Directory => true,
            pairfinder_core::EntryKind::Symlink => std::fs::metadata(&entry.path)?.is_dir(),
            _ => false,
        };
        out.write_all(if directory { b"d" } else { b"f" })?;
        out.write_all(entry.path.as_os_str().as_bytes())?;
        out.write_all(&[0])?;
        count += 1;
        if count == 1 || count % 128 == 0 {
            out.flush()?;
        }
        Ok(())
    })?;
    out.flush()?;
    Ok(())
}

#[cfg(not(unix))]
fn main() {
    eprintln!("The macOS listing adapter requires Unix paths.");
    std::process::exit(1);
}
