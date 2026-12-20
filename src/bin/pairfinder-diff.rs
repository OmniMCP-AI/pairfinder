use pairfinder_core::text_diff::diff_files;
use std::env;
use std::io::{self, Write};
use std::sync::atomic::AtomicBool;

fn main() {
    if let Err(error) = run() {
        eprintln!("{error}");
        std::process::exit(1);
    }
}

fn run() -> io::Result<()> {
    let args: Vec<_> = env::args_os().skip(1).collect();
    let [left, right] = args.as_slice() else {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "expected: pairfinder-diff left-file right-file",
        ));
    };
    let result = diff_files(left, right, &AtomicBool::new(false));
    let mut output = io::stdout().lock();
    serde_json::to_writer(&mut output, &result).map_err(io::Error::other)?;
    writeln!(output)
}
