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
            "expected: find folder name [from until] | inspect folder basename | scope folder | answer folder scope (question on stdin) | passage folder scope relative-path line | session folder scope",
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
        [action, root, scope] if action == "session" => {
            return session(Path::new(root), utf8(scope)?, &mut out);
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

#[cfg(unix)]
fn session(root: &std::path::Path, scope: &str, out: &mut impl io::Write) -> io::Result<()> {
    use pairfinder_core::folder_query::sources::SourceIndex;
    use serde::{Deserialize, Serialize};
    use std::io::{BufRead, Read};
    use std::os::unix::ffi::OsStrExt;
    use std::path::Path;

    #[derive(Deserialize)]
    struct Location {
        path: Vec<u8>,
        page: Option<usize>,
        line: usize,
        revision: String,
    }

    #[derive(Deserialize)]
    #[serde(untagged)]
    enum Request {
        Question {
            question: String,
            #[serde(default)]
            recognize_scans: bool,
        },
        Passage {
            citation: Location,
        },
    }

    #[derive(Serialize)]
    #[serde(rename_all = "snake_case")]
    enum Reply<T> {
        Result(T),
        Error(String),
    }

    fn reply<T: Serialize>(out: &mut impl io::Write, result: io::Result<T>) -> io::Result<()> {
        let message = match result {
            Ok(result) => Reply::Result(result),
            Err(error) => Reply::Error(error.to_string()),
        };
        serde_json::to_writer(&mut *out, &message).map_err(io::Error::other)?;
        writeln!(out)?;
        out.flush()
    }

    let mut input = io::stdin().lock();
    let mut source_index = SourceIndex::new(root, scope);
    let mut line = Vec::new();
    loop {
        line.clear();
        if (&mut input).take(32 * 1024).read_until(b'\n', &mut line)? == 0 {
            return Ok(());
        }
        if line.last() != Some(&b'\n') {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "Incomplete folder query request.",
            ));
        }
        match serde_json::from_slice(&line).map_err(io::Error::other)? {
            Request::Question {
                question,
                recognize_scans,
            } => {
                let result = if recognize_scans {
                    source_index.answer_with_ocr(&question)
                } else {
                    source_index.answer(&question)
                };
                reply(out, result)?;
            }
            Request::Passage { citation } => {
                let path = Path::new(OsStr::from_bytes(&citation.path));
                reply(
                    out,
                    source_index.cited_passage(
                        path,
                        citation.page,
                        citation.line,
                        &citation.revision,
                    ),
                )?;
            }
        }
    }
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
