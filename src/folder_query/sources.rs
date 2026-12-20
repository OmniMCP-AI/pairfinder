//! Live, descriptor-relative evidence retrieval from one explicitly authorized directory.

use super::{invalid, open_root, DIRECTORY_FLAGS, MAX_DEPTH, MAX_ENTRIES};
use crate::text_diff::{read_open_text, MAX_FILE_BYTES};
use rustix::fs::{self, AtFlags, Dir, FileType, Mode, OFlags, Stat};
use serde::Serialize;
use std::collections::{BTreeMap, BTreeSet};
use std::ffi::OsStr;
use std::fs::File;
use std::io;
use std::os::unix::ffi::OsStrExt;
use std::path::{Component, Path};
use std::sync::atomic::AtomicBool;

const MAX_SOURCES: usize = 128;
const MAX_SOURCE_BYTES: u64 = 16 * 1024 * 1024;
const MAX_CITATIONS: usize = 8;
const MAX_ISSUES: usize = 8;

#[derive(Debug, Serialize)]
pub struct Citation {
    pub path: Vec<u8>,
    pub line: usize,
    pub text: String,
}

#[derive(Debug, Serialize)]
pub struct SourceIssue {
    pub path: Vec<u8>,
    pub reason: String,
}

#[derive(Debug, Default, Serialize)]
pub struct Answer {
    pub citations: Vec<Citation>,
    pub sufficient: bool,
    pub conflicts: Vec<String>,
    pub read: usize,
    pub unreadable: usize,
    pub skipped: usize,
    pub limited: bool,
    pub matching_lines: usize,
    pub issues: Vec<SourceIssue>,
}

#[derive(Debug, Serialize)]
pub struct Passage {
    pub line: usize,
    pub first_line: usize,
    pub lines: Vec<String>,
}

/// Identify an explicitly selected local folder so replacing or remounting it
/// requires new approval. This value carries no access beyond OS permissions.
pub fn source_scope(root: &Path) -> io::Result<String> {
    let directory = source_root(root)?;
    Ok(scope_id(&fs::fstat(directory.fd()?)?))
}

pub fn answer(root: &Path, scope: &str, question: &str) -> io::Result<Answer> {
    if question.len() > 512 {
        return Err(invalid("Enter a question of up to 512 bytes."));
    }
    let lower = question.to_lowercase();
    let terms: BTreeSet<_> = words(&lower)
        .filter(|word| !is_question_word(word))
        .collect();
    if terms.is_empty() {
        return Err(invalid(
            "Include a specific subject to look for in the folder.",
        ));
    }
    let (directory, device) = check_scope(root, scope)?;
    let mut scanner = Scanner {
        terms,
        device,
        visited: 0,
        attempted: 0,
        bytes: 0,
        candidates: Vec::new(),
        answer: Answer::default(),
    };
    scanner.visit(directory, Path::new(""), 0);
    check_scope(root, scope)?;
    scanner.answer.sufficient = scanner.candidates.first().is_some_and(|best| {
        best.relevance.matched == scanner.terms.len() && best.relevance.adds_information
    });
    scanner.answer.citations = scanner
        .candidates
        .into_iter()
        .map(|candidate| candidate.citation)
        .collect();
    scanner.answer.conflicts = conflicts(&scanner.answer.citations);
    Ok(scanner.answer)
}

/// Open a citation again under the same scope and return numbered surrounding lines.
pub fn passage(root: &Path, scope: &str, relative: &Path, line: usize) -> io::Result<Passage> {
    let (directory, device) = check_scope(root, scope)?;
    let mut directory = directory;
    let mut names = relative
        .as_os_str()
        .as_bytes()
        .split(|&byte| byte == b'/')
        .peekable();
    let mut depth = 0;
    while let Some(raw_name) = names.next() {
        let name = OsStr::from_bytes(raw_name);
        if raw_name.is_empty() || raw_name.starts_with(b".") || depth > MAX_DEPTH {
            return Err(invalid(
                "Choose a cited source inside the authorized folder.",
            ));
        }
        let stat = fs::statat(directory.fd()?, name, AtFlags::SYMLINK_NOFOLLOW)?;
        if stat.st_dev as u64 != device {
            return Err(invalid("The cited source is on another volume."));
        }
        if names.peek().is_some() {
            directory = child_directory(&directory, name, &stat)?;
            depth += 1;
            continue;
        }
        if !supported(Path::new(name)) || line == 0 {
            break;
        }
        let text = read_source(&directory, name, &stat).map_err(io::Error::other)?;
        let first_line = line.saturating_sub(2).max(1);
        let lines: Vec<_> = text
            .lines()
            .skip(first_line - 1)
            .take(line - first_line + 3)
            .map(str::to_owned)
            .collect();
        if lines.len() <= line - first_line {
            return Err(invalid(
                "The cited line no longer exists. Ask again for current evidence.",
            ));
        }
        check_scope(root, scope)?;
        return Ok(Passage {
            line,
            first_line,
            lines,
        });
    }
    Err(invalid("Choose a cited line in an authorized text source."))
}

fn source_root(root: &Path) -> io::Result<Dir> {
    if !root.is_absolute()
        || root.parent().is_none()
        || root.components().any(|part| part == Component::ParentDir)
    {
        return Err(invalid("Choose a local folder below the filesystem root."));
    }
    open_root(root)
}

fn scope_id(stat: &Stat) -> String {
    format!("{}:{}", stat.st_dev, stat.st_ino)
}

fn check_scope(root: &Path, scope: &str) -> io::Result<(Dir, u64)> {
    let directory = source_root(root)?;
    let stat = fs::fstat(directory.fd()?)?;
    if scope != scope_id(&stat) {
        return Err(invalid(
            "The authorized folder has changed. Allow the current folder and ask again.",
        ));
    }
    Ok((directory, stat.st_dev as u64))
}

#[derive(PartialEq, Eq, PartialOrd, Ord)]
struct Relevance {
    matched: usize,
    adds_information: bool,
    has_field: bool,
}

struct Candidate {
    relevance: Relevance,
    citation: Citation,
}

struct Scanner<'a> {
    terms: BTreeSet<&'a str>,
    device: u64,
    visited: usize,
    attempted: usize,
    bytes: u64,
    candidates: Vec<Candidate>,
    answer: Answer,
}

impl Scanner<'_> {
    fn visit(&mut self, mut directory: Dir, parent: &Path, depth: usize) {
        while let Some(entry) = directory.read() {
            let entry = match entry {
                Ok(entry) => entry,
                Err(error) => {
                    self.issue(parent, error.to_string());
                    return;
                }
            };
            let raw_name = entry.file_name().to_bytes();
            if matches!(raw_name, b"." | b"..") {
                continue;
            }
            if self.answer.limited || self.visited == MAX_ENTRIES {
                self.answer.limited = true;
                return;
            }
            self.visited += 1;
            let name = OsStr::from_bytes(raw_name);
            let path = parent.join(name);
            if raw_name.starts_with(b".") {
                self.answer.skipped += 1;
                continue;
            }
            if let Err(error) = self.inspect(&directory, name, &path, depth) {
                self.issue(&path, error.to_string());
            }
        }
    }

    fn inspect(
        &mut self,
        directory: &Dir,
        name: &OsStr,
        path: &Path,
        depth: usize,
    ) -> io::Result<()> {
        let stat = fs::statat(directory.fd()?, name, AtFlags::SYMLINK_NOFOLLOW)?;
        if stat.st_dev as u64 != self.device {
            self.answer.skipped += 1;
            return Ok(());
        }
        match FileType::from_raw_mode(stat.st_mode) {
            FileType::Directory if depth < MAX_DEPTH => {
                self.visit(child_directory(directory, name, &stat)?, path, depth + 1);
            }
            FileType::RegularFile if supported(path) => {
                let size = stat.st_size.max(0) as u64;
                let readable_size = if size <= MAX_FILE_BYTES as u64 {
                    size
                } else {
                    0
                };
                if self.attempted == MAX_SOURCES || self.bytes + readable_size > MAX_SOURCE_BYTES {
                    self.answer.limited = true;
                    return Ok(());
                }
                self.attempted += 1;
                self.bytes += readable_size;
                match read_source(directory, name, &stat) {
                    Ok(text) => {
                        self.answer.read += 1;
                        self.collect(path, &text);
                    }
                    Err(reason) => self.issue(path, reason),
                }
            }
            _ => self.answer.skipped += 1,
        }
        Ok(())
    }

    fn issue(&mut self, path: &Path, reason: String) {
        self.answer.unreadable += 1;
        if self.answer.issues.len() < MAX_ISSUES {
            self.answer.issues.push(SourceIssue {
                path: path_bytes(path),
                reason,
            });
        }
    }

    fn collect(&mut self, path: &Path, text: &str) {
        let mut best: Option<(Relevance, usize, &str)> = None;
        for (index, text) in text.lines().enumerate() {
            let lower = text.to_lowercase();
            let matched: BTreeSet<_> = words(&lower)
                .filter(|word| self.terms.contains(word))
                .collect();
            if matched.is_empty() {
                continue;
            }
            self.answer.matching_lines += 1;
            let relevance = Relevance {
                matched: matched.len(),
                adds_information: !text.trim_start().starts_with('#')
                    && words(&lower)
                        .any(|word| !self.terms.contains(word) && !is_question_word(word)),
                has_field: split_field(&lower).is_some(),
            };
            if best
                .as_ref()
                .is_none_or(|(previous, _, _)| relevance > *previous)
            {
                best = Some((relevance, index + 1, text));
            }
        }
        let Some((relevance, line, text)) = best else {
            return;
        };
        // One citation per source keeps repeated text from crowding out other files.
        let path = path.as_os_str().as_bytes();
        let position = self.candidates.partition_point(|item| {
            item.relevance > relevance
                || (item.relevance == relevance && item.citation.path.as_slice() < path)
        });
        if position < MAX_CITATIONS {
            self.candidates.insert(
                position,
                Candidate {
                    relevance,
                    citation: Citation {
                        path: path.to_vec(),
                        line,
                        text: text.to_owned(),
                    },
                },
            );
            self.candidates.truncate(MAX_CITATIONS);
        }
    }
}

fn child_directory(directory: &Dir, name: &OsStr, expected: &Stat) -> io::Result<Dir> {
    let child = fs::openat(directory.fd()?, name, DIRECTORY_FLAGS, Mode::empty())?;
    if !same_entry(expected, &fs::fstat(&child)?) {
        return Err(io::Error::other("Folder changed during search."));
    }
    Ok(Dir::new(child)?)
}

fn read_source(directory: &Dir, name: &OsStr, expected: &Stat) -> Result<String, String> {
    if FileType::from_raw_mode(expected.st_mode) != FileType::RegularFile {
        return Err("Expected a regular text file.".into());
    }
    let parent = directory.fd().map_err(read_error)?;
    let flags = OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC;
    let file = fs::openat(parent, name, flags, Mode::empty()).map_err(read_error)?;
    if !same_file_state(expected, &fs::fstat(&file).map_err(read_error)?) {
        return Err("Source changed before reading.".into());
    }
    let file = File::from(file);
    let metadata = file.metadata().map_err(read_error)?;
    let text = read_open_text(file, &metadata, &AtomicBool::new(false))?;
    let current = fs::statat(parent, name, AtFlags::SYMLINK_NOFOLLOW).map_err(read_error)?;
    if !same_file_state(expected, &current) {
        return Err("Source changed while reading.".into());
    }
    Ok(text)
}

fn read_error(error: impl std::fmt::Display) -> String {
    format!("Cannot read source ({error}).")
}

fn same_entry(expected: &Stat, actual: &Stat) -> bool {
    expected.st_dev == actual.st_dev && expected.st_ino == actual.st_ino
}

fn same_file_state(expected: &Stat, actual: &Stat) -> bool {
    same_entry(expected, actual)
        && expected.st_size == actual.st_size
        && expected.st_mtime == actual.st_mtime
        && expected.st_mtime_nsec == actual.st_mtime_nsec
        && expected.st_ctime == actual.st_ctime
        && expected.st_ctime_nsec == actual.st_ctime_nsec
}

fn conflicts(citations: &[Citation]) -> Vec<String> {
    let mut values = BTreeMap::<String, BTreeSet<String>>::new();
    for citation in citations {
        let lower = citation
            .text
            .trim_start_matches([' ', '\t', '-', '*'])
            .to_lowercase();
        let Some((label, value)) = split_field(&lower) else {
            continue;
        };
        let label = words(label.trim_start().trim_start_matches("the "))
            .collect::<Vec<_>>()
            .join(" ");
        let value = words(value).collect::<Vec<_>>().join(" ");
        if !label.is_empty() && !value.is_empty() {
            values.entry(label).or_default().insert(value);
        }
    }
    values
        .into_iter()
        .filter_map(|(label, variants)| (variants.len() > 1).then_some(label))
        .collect()
}

fn split_field(text: &str) -> Option<(&str, &str)> {
    text.split_once(':').or_else(|| text.split_once(" is "))
}

fn path_bytes(path: &Path) -> Vec<u8> {
    path.as_os_str().as_bytes().to_vec()
}

fn supported(path: &Path) -> bool {
    path.extension().and_then(OsStr::to_str).is_some_and(|ext| {
        ["md", "markdown", "txt"]
            .iter()
            .any(|allowed| ext.eq_ignore_ascii_case(allowed))
    })
}

fn words(text: &str) -> impl Iterator<Item = &str> {
    text.split(|character: char| !character.is_alphanumeric())
        .filter(|word| !word.is_empty())
}

fn is_question_word(word: &str) -> bool {
    matches!(
        word,
        "a" | "an"
            | "and"
            | "are"
            | "about"
            | "be"
            | "can"
            | "did"
            | "do"
            | "does"
            | "for"
            | "from"
            | "how"
            | "i"
            | "in"
            | "is"
            | "it"
            | "me"
            | "of"
            | "on"
            | "or"
            | "s"
            | "say"
            | "show"
            | "tell"
            | "the"
            | "this"
            | "to"
            | "was"
            | "were"
            | "what"
            | "when"
            | "where"
            | "which"
            | "who"
            | "why"
            | "will"
            | "with"
            | "you"
    )
}
