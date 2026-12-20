use std::io;

fn main() {
    if let Err(error) = run() {
        eprintln!("{error}");
        std::process::exit(1);
    }
}

#[cfg(unix)]
fn run() -> io::Result<()> {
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
            _ => return Err(invalid()),
        }
    }
    let mut review = review_folder(&root, options)?;
    review.purpose_error = purpose_error;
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
