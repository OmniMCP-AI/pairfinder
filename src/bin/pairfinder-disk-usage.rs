#[cfg(unix)]
fn main() -> std::process::ExitCode {
    match run() {
        Ok(()) => std::process::ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("{error}");
            std::process::ExitCode::FAILURE
        }
    }
}

#[cfg(unix)]
fn run() -> std::io::Result<()> {
    use pairfinder_core::disk_usage::{scan, Event};
    use std::io::{self, Write};
    use std::sync::atomic::AtomicBool;

    let mut args = std::env::args_os().skip(1);
    let root = args
        .next()
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "directory path required"))?;
    let drill: Vec<_> = args.collect();
    let mut out = io::BufWriter::new(io::stdout().lock());
    scan(root, &drill, &AtomicBool::new(false), |event| {
        serde_json::to_writer(&mut out, &event).map_err(io::Error::other)?;
        writeln!(out)?;
        if matches!(event, Event::Progress(_) | Event::Finished(_)) {
            out.flush()?;
        }
        Ok(())
    })?;
    Ok(())
}

#[cfg(not(unix))]
fn main() {
    eprintln!("Disk usage scanning requires Unix filesystem metadata.");
    std::process::exit(1);
}
