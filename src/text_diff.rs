//! Bounded, read-only comparisons of two selected files.

use serde::Serialize;
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};

#[cfg(unix)]
use std::{
    fs::{self, Metadata, OpenOptions},
    io::{self, Read},
    os::unix::fs::{MetadataExt, OpenOptionsExt},
    time::{Duration, Instant},
};

#[cfg(unix)]
use similar::{DiffTag, TextDiff as LineDiff};

#[derive(Debug, PartialEq, Eq, Serialize)]
#[serde(tag = "status", rename_all = "snake_case")]
pub enum TextDiff {
    Compared { identical: bool, rows: Vec<DiffRow> },
    Skipped { inputs: Vec<SkippedInput> },
    WorkLimit { milliseconds: u64 },
    Cancelled,
}

#[derive(Debug, PartialEq, Eq, Serialize)]
pub struct SkippedInput {
    pub side: DiffSide,
    pub reason: String,
}

#[derive(Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum DiffSide {
    Left,
    Right,
}

#[derive(Debug, PartialEq, Eq, Serialize)]
pub struct DiffRow {
    pub kind: DiffKind,
    pub left: Option<DiffLine>,
    pub right: Option<DiffLine>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum DiffKind {
    Equal,
    Delete,
    Insert,
    Replace,
}

#[derive(Debug, PartialEq, Eq, Serialize)]
pub struct DiffLine {
    pub number: usize,
    pub text: String,
    pub ending: LineEnding,
}

#[derive(Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum LineEnding {
    Lf,
    Crlf,
    NoNewline,
}

#[cfg(unix)]
pub(crate) const MAX_FILE_BYTES: usize = 512 * 1024;
#[cfg(unix)]
const MAX_LINES: usize = 2_000;
#[cfg(unix)]
pub(crate) const MAX_LINE_BYTES: usize = 8 * 1024;
#[cfg(unix)]
pub(crate) const ALIGNMENT_MILLISECONDS: u64 = 250;

/// Compare UTF-8 regular files on Unix. The final path component cannot be a
/// symlink. Use trusted paths and filesystems. The reads are not a common
/// snapshot. Cancellation is checked between reads and alignment steps.
/// If either input is skipped, the pair has no diff rows.
pub fn diff_files(
    left: impl AsRef<Path>,
    right: impl AsRef<Path>,
    cancel: &AtomicBool,
) -> TextDiff {
    let mut inputs = Vec::new();
    let mut texts = Vec::with_capacity(2);
    for (side, path) in [
        (DiffSide::Left, left.as_ref()),
        (DiffSide::Right, right.as_ref()),
    ] {
        if cancel.load(Ordering::Relaxed) {
            return TextDiff::Cancelled;
        }
        match read_text(path, cancel) {
            Ok(text) => texts.push(text),
            Err(reason) => inputs.push(SkippedInput { side, reason }),
        }
    }
    if cancel.load(Ordering::Relaxed) {
        return TextDiff::Cancelled;
    }
    if !inputs.is_empty() {
        return TextDiff::Skipped { inputs };
    }
    align(&texts[0], &texts[1], cancel)
}

#[cfg(unix)]
pub(crate) fn read_text(path: &Path, cancel: &AtomicBool) -> Result<String, String> {
    read_file(path, cancel, read_open_text)
}

#[cfg(unix)]
pub(crate) fn read_utf8_file(path: &Path, cancel: &AtomicBool) -> Result<String, String> {
    read_file(path, cancel, read_open_utf8)
}

#[cfg(unix)]
fn read_file(
    path: &Path,
    cancel: &AtomicBool,
    read: impl FnOnce(fs::File, &Metadata, &AtomicBool) -> Result<String, String>,
) -> Result<String, String> {
    let expected = fs::symlink_metadata(path).map_err(read_failure)?;
    check_text_file(&expected)?;
    let file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
        .map_err(read_failure)?;
    let text = read(file, &expected, cancel)?;
    if !same_state(
        &expected,
        &fs::symlink_metadata(path).map_err(read_failure)?,
    ) {
        return Err("File changed while reading.".into());
    }
    Ok(text)
}

#[cfg(unix)]
fn check_text_file(expected: &Metadata) -> Result<(), String> {
    if !expected.is_file() {
        return Err(
            "Expected a regular file. Folders, links and special files are skipped.".into(),
        );
    }
    if expected.len() > MAX_FILE_BYTES as u64 {
        return Err(format!(
            "File has {} bytes. The limit is {MAX_FILE_BYTES} bytes.",
            expected.len()
        ));
    }
    Ok(())
}

/// Read an already opened regular file using the same limits as text diff and the wiki.
/// The caller is responsible for safely opening and revalidating its directory entry.
#[cfg(unix)]
pub(crate) fn read_open_text(
    file: fs::File,
    expected: &Metadata,
    cancel: &AtomicBool,
) -> Result<String, String> {
    let text = read_open_utf8(file, expected, cancel)?;
    check_text_lines(&text, cancel)?;
    Ok(text)
}

#[cfg(unix)]
fn read_open_utf8(
    mut file: fs::File,
    expected: &Metadata,
    cancel: &AtomicBool,
) -> Result<String, String> {
    check_text_file(expected)?;
    if !same_state(expected, &file.metadata().map_err(read_failure)?) {
        return Err("File changed before reading.".into());
    }

    let expected_len = expected.len() as usize;
    let mut bytes = Vec::with_capacity(expected_len);
    let mut chunk = [0; 16 * 1024];
    loop {
        if cancel.load(Ordering::Relaxed) {
            return Err("Reading cancelled.".into());
        }
        let capacity = chunk.len().min(expected_len + 1 - bytes.len());
        let count = match file.read(&mut chunk[..capacity]) {
            Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
            result => result.map_err(read_failure)?,
        };
        if count == 0 {
            break;
        }
        bytes.extend_from_slice(&chunk[..count]);
        if bytes.len() > expected_len {
            return Err("File changed while reading.".into());
        }
    }
    if bytes.len() != expected_len || !same_state(expected, &file.metadata().map_err(read_failure)?)
    {
        return Err("File changed while reading.".into());
    }
    String::from_utf8(bytes)
        .map_err(|_| "Binary data or unsupported encoding. Expected UTF-8 text.".to_owned())
}

#[cfg(unix)]
pub(crate) fn check_text_lines(text: &str, cancel: &AtomicBool) -> Result<(), String> {
    for (index, line) in text.split_inclusive('\n').enumerate() {
        if cancel.load(Ordering::Relaxed) {
            return Err("Reading cancelled.".into());
        }
        if index == MAX_LINES {
            return Err(format!("File exceeds the {MAX_LINES}-line limit."));
        }
        let (content, _) = split_ending(line);
        if content.len() > MAX_LINE_BYTES {
            return Err(format!(
                "Line {} has {} bytes. The limit is {MAX_LINE_BYTES} bytes per line.",
                index + 1,
                content.len()
            ));
        }
        if content
            .chars()
            .any(|character| character.is_control() && character != '\t')
        {
            return Err(format!(
                "Line {} contains control characters. Expected UTF-8 text with LF or CRLF line endings.",
                index + 1
            ));
        }
    }
    Ok(())
}

#[cfg(unix)]
fn read_failure(error: io::Error) -> String {
    format!("Cannot read file ({error}).")
}

#[cfg(unix)]
fn same_state(expected: &Metadata, actual: &Metadata) -> bool {
    actual.is_file()
        && expected.dev() == actual.dev()
        && expected.ino() == actual.ino()
        && expected.len() == actual.len()
        && expected.mtime() == actual.mtime()
        && expected.mtime_nsec() == actual.mtime_nsec()
        && expected.ctime() == actual.ctime()
        && expected.ctime_nsec() == actual.ctime_nsec()
}

#[cfg(unix)]
pub(crate) fn align(left: &str, right: &str, cancel: &AtomicBool) -> TextDiff {
    let left_lines: Vec<_> = left.split_inclusive('\n').collect();
    let right_lines: Vec<_> = right.split_inclusive('\n').collect();
    let deadline = Instant::now() + Duration::from_millis(ALIGNMENT_MILLISECONDS);
    let diff = LineDiff::configure()
        .deadline(deadline)
        .diff_slices(&left_lines, &right_lines);
    if cancel.load(Ordering::Relaxed) {
        return TextDiff::Cancelled;
    }
    if Instant::now() >= deadline {
        return TextDiff::WorkLimit {
            milliseconds: ALIGNMENT_MILLISECONDS,
        };
    }

    let mut rows = Vec::new();
    for op in diff.ops() {
        let (_, left_range, right_range) = op.as_tag_tuple();
        for offset in 0..left_range.len().max(right_range.len()) {
            if cancel.load(Ordering::Relaxed) {
                return TextDiff::Cancelled;
            }
            let left = (left_range.start + offset < left_range.end)
                .then(|| line_at(&left_lines, left_range.start + offset));
            let right = (right_range.start + offset < right_range.end)
                .then(|| line_at(&right_lines, right_range.start + offset));
            let kind = match (&left, &right) {
                (Some(_), Some(_)) if op.tag() == DiffTag::Equal => DiffKind::Equal,
                (Some(_), Some(_)) => DiffKind::Replace,
                (Some(_), None) => DiffKind::Delete,
                (None, Some(_)) => DiffKind::Insert,
                (None, None) => unreachable!("diff operation contains at least one line"),
            };
            rows.push(DiffRow { kind, left, right });
        }
    }
    TextDiff::Compared {
        identical: left == right,
        rows,
    }
}

#[cfg(unix)]
fn line_at(lines: &[&str], index: usize) -> DiffLine {
    let (text, ending) = split_ending(lines[index]);
    DiffLine {
        number: index + 1,
        text: text.to_owned(),
        ending,
    }
}

#[cfg(unix)]
fn split_ending(line: &str) -> (&str, LineEnding) {
    if let Some(text) = line.strip_suffix("\r\n") {
        (text, LineEnding::Crlf)
    } else if let Some(text) = line.strip_suffix('\n') {
        (text, LineEnding::Lf)
    } else {
        (line, LineEnding::NoNewline)
    }
}

#[cfg(not(unix))]
pub(crate) fn read_text(_: &Path, _: &AtomicBool) -> Result<String, String> {
    Err("Safe file reads for text diff are unavailable on this platform.".into())
}

#[cfg(not(unix))]
fn align(_: &str, _: &str, _: &AtomicBool) -> TextDiff {
    unreachable!("this platform cannot read inputs for text diff")
}
