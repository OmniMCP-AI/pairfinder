#[cfg(unix)]
use pairfinder_core::{csv::compare_csv_files, json_compare::compare_json_files};
use pairfinder_core::{text_diff::diff_files, text_merge::merge_files};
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
    let cancel = AtomicBool::new(false);
    let mut output = io::stdout().lock();
    match args.as_slice() {
        #[cfg(unix)]
        [mode, left, right] if mode == "--json" => {
            serde_json::to_writer(&mut output, &compare_json_files(left, right, &cancel))
        }
        #[cfg(unix)]
        [mode, left, right] if mode == "--csv" => {
            serde_json::to_writer(&mut output, &compare_csv_files(left, right, &cancel))
        }
        [left, right] => serde_json::to_writer(&mut output, &diff_files(left, right, &cancel)),
        [mode, base, left, right] if mode == "--three-way" => {
            serde_json::to_writer(&mut output, &merge_files(base, left, right, &cancel))
        }
        _ => {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "expected: pairfinder-diff [--json|--csv] left-file right-file or pairfinder-diff --three-way base-file left-file right-file",
            ));
        }
    }
    .map_err(io::Error::other)?;
    writeln!(output)
}
