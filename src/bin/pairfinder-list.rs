use std::ffi::OsStr;
use std::io::{self, Write};
#[cfg(unix)]
use std::os::unix::ffi::OsStrExt;
use std::path::Path;
use std::process::ExitCode;

fn main() -> ExitCode {
    let args: Vec<_> = std::env::args_os().skip(1).collect();
    let result = match args.as_slice() {
        [flag, path] if flag == "--json" => list_json(Path::new(path)),
        [path, ..] => list_native(path),
        [] => Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "directory path required",
        )),
    };
    match result {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("{error}");
            ExitCode::FAILURE
        }
    }
}

fn list_json(path: &Path) -> io::Result<()> {
    use pairfinder_core::EntryKind;
    use serde_json::json;

    let entries = pairfinder_core::list_directory(path)?
        .into_iter()
        .filter_map(|entry| {
            let name = entry.path.file_name()?.to_str()?;
            let kind = match entry.metadata.map(|metadata| metadata.kind) {
                Ok(EntryKind::Directory) => "directory",
                Ok(EntryKind::File) => "file",
                Ok(EntryKind::Symlink) => "symlink",
                Ok(EntryKind::Other) => "other",
                Err(_) => "unavailable",
            };
            Some(json!({ "name": name, "kind": kind }))
        })
        .collect::<Vec<_>>();
    let mut output = io::stdout().lock();
    serde_json::to_writer(&mut output, &entries)?;
    writeln!(output)
}

#[cfg(unix)]
fn list_native(path: &OsStr) -> io::Result<()> {
    let stdout = io::stdout();
    let mut out = io::BufWriter::new(stdout.lock());
    let mut count = 0usize;
    let mut metadata_failures = 0usize;
    let mut first_failure = None;
    let mut emit =
        |out: &mut io::BufWriter<_>, path: &Path, kind: io::Result<std::fs::FileType>| {
            let marker = match kind {
                Ok(kind) if kind.is_dir() => b'd',
                Ok(kind) if kind.is_file() => b'f',
                Ok(_) => b'u',
                Err(error) => {
                    metadata_failures += 1;
                    first_failure.get_or_insert_with(|| (path.to_owned(), error));
                    b'u'
                }
            };
            out.write_all(&[marker])?;
            out.write_all(path.as_os_str().as_bytes())?;
            out.write_all(&[0])?;
            count += 1;
            if count == 1 || count % 128 == 0 {
                out.flush()?;
            }
            Ok::<_, io::Error>(())
        };
    let mut links = Vec::new();
    let mut listing = Ok(());
    for entry in std::fs::read_dir(path)? {
        let entry = match entry {
            Ok(entry) => entry,
            Err(error) => {
                listing = Err(error);
                break;
            }
        };
        let path = entry.path();
        let kind = entry.file_type();
        if kind.as_ref().is_ok_and(|kind| kind.is_symlink()) {
            links.push(path);
        } else {
            emit(&mut out, &path, kind)?;
        }
    }
    if !links.is_empty() {
        // A target can reside on a slow volume. Deliver ordinary rows before
        // any of these lookups, including rows still in the output buffer.
        out.flush()?;
        for path in links {
            let kind = std::fs::metadata(&path).map(|target| target.file_type());
            emit(&mut out, &path, kind)?;
        }
    }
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
fn list_native(_: &OsStr) -> io::Result<()> {
    Err(io::Error::new(
        io::ErrorKind::Unsupported,
        "Use --json to list directories on this platform.",
    ))
}
