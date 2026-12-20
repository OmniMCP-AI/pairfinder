#[cfg(unix)]
fn main() {
    use std::{
        env,
        io::{self, Write},
        path::Path,
    };

    let result = (|| {
        let mut args = env::args_os().skip(1);
        let root = args
            .next()
            .filter(|_| args.next().is_none())
            .ok_or_else(|| {
                io::Error::new(
                    io::ErrorKind::InvalidInput,
                    "expected: pairfinder-revisions folder",
                )
            })?;
        let report = pairfinder_core::document_revisions::review_folder(Path::new(&root))?;
        let mut output = io::stdout().lock();
        serde_json::to_writer(&mut output, &report)?;
        writeln!(output)
    })();
    if let Err(error) = result {
        eprintln!("{error}");
        std::process::exit(1);
    }
}

#[cfg(not(unix))]
fn main() {
    eprintln!("Document revisions are unavailable on this platform.");
    std::process::exit(1);
}
