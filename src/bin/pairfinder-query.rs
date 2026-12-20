#[cfg(unix)]
use std::ffi::OsStr;
use std::io;

fn main() {
    if let Err(error) = run() {
        eprintln!("{error}");
        std::process::exit(1);
    }
}

#[cfg(unix)]
fn run() -> io::Result<()> {
    use pairfinder_core::folder_query::{find, inspect, sources};
    use std::io::{Read, Write};
    use std::path::Path;

    let args: Vec<_> = std::env::args_os().skip(1).collect();
    let mut out = std::io::stdout().lock();
    let invalid = || {
        io::Error::new(
            io::ErrorKind::InvalidInput,
            "expected: find folder name [from until] | inspect folder basename | scope folder | answer folder scope (question on stdin) | passage folder scope relative-path line",
        )
    };
    let date = |value: &std::ffi::OsStr| {
        value
            .to_str()
            .and_then(|text| text.parse::<i64>().ok())
            .ok_or_else(invalid)
    };
    let result = match args.as_slice() {
        [action, root] if action == "scope" => {
            serde_json::to_writer(&mut out, &sources::source_scope(Path::new(root))?)
        }
        [action, root, scope] if action == "answer" => {
            let mut question = String::new();
            io::stdin()
                .take(sources::MAX_QUESTION_BYTES as u64 + 1)
                .read_to_string(&mut question)?;
            serde_json::to_writer(
                &mut out,
                &sources::answer(Path::new(root), utf8(scope)?, &question)?,
            )
        }
        [action, root, scope, path, line] if action == "passage" => {
            let line = line
                .to_str()
                .and_then(|text| text.parse().ok())
                .ok_or_else(invalid)?;
            serde_json::to_writer(
                &mut out,
                &sources::passage(Path::new(root), utf8(scope)?, Path::new(path), line)?,
            )
        }
        [action, root, name] if action == "inspect" => {
            serde_json::to_writer(&mut out, &inspect(Path::new(root), name)?)
        }
        [action, root, name, range @ ..] if action == "find" => {
            let modified = match range {
                [] => None,
                [start, end] => Some(date(start)?..date(end)?),
                _ => return Err(invalid()),
            };
            let name = name.to_str().ok_or_else(invalid)?;
            serde_json::to_writer(&mut out, &find(Path::new(root), name, modified)?)
        }
        _ => return Err(invalid()),
    };
    result.map_err(io::Error::other)?;
    writeln!(out)
}

#[cfg(not(unix))]
fn run() -> io::Result<()> {
    Err(io::Error::new(
        io::ErrorKind::Unsupported,
        "Local folder questions are unavailable on this platform.",
    ))
}

#[cfg(unix)]
fn utf8(value: &OsStr) -> io::Result<&str> {
    value
        .to_str()
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "Expected UTF-8 input."))
}
