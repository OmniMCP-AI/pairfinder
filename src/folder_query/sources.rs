//! Live, descriptor-relative evidence retrieval from one explicitly authorized directory.

use super::{invalid, open_root, DIRECTORY_FLAGS, MAX_DEPTH, MAX_ENTRIES};
use crate::{
    csv,
    text_diff::{read_open_text, MAX_FILE_BYTES},
};
use rustix::fs::{self, AtFlags, Dir, FileType, Mode, OFlags, Stat};
use serde::Serialize;
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet};
use std::ffi::OsStr;
use std::fs::File;
use std::io::{self, Read};
use std::os::unix::ffi::OsStrExt;
use std::path::{Component, Path, PathBuf};
use std::sync::atomic::AtomicBool;

pub(crate) mod docx;
pub(crate) mod odt;
mod package_xml;
#[cfg(target_os = "macos")]
pub(crate) mod pdf;

pub const MAX_QUESTION_BYTES: usize = 512;

const MAX_SOURCES: usize = 128;
const MAX_SOURCE_BYTES: u64 = 16 * 1024 * 1024;
const MAX_CITATIONS: usize = 8;
const MAX_CONFLICT_FIELDS: usize = 8;
const MAX_ISSUES: usize = 8;
const MAX_OCR_PAGES: usize = 8;

#[derive(Debug, Serialize)]
pub struct Citation {
    pub path: Vec<u8>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub page: Option<usize>,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub ocr: bool,
    pub line: usize,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub csv: Option<csv::RowLocation>,
    pub text: String,
    pub revision: String,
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
    pub conflicts: Vec<Conflict>,
    pub conflicts_limited: bool,
    pub read: usize,
    pub partial: usize,
    pub unreadable: usize,
    pub skipped: usize,
    pub limited: bool,
    pub matching_lines: usize,
    pub issues: Vec<SourceIssue>,
}

#[derive(Debug, Serialize)]
pub struct Conflict {
    pub field: String,
    pub citations: [Citation; 2],
}

#[derive(Debug, Serialize)]
pub struct Passage {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub page: Option<usize>,
    pub line: usize,
    pub first_line: usize,
    pub lines: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub csv: Option<csv::RowLocation>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub csv_header: Option<String>,
}

/// Identify an explicitly selected local folder so replacing or remounting it
/// requires new approval. This value carries no access beyond OS permissions.
pub fn source_scope(root: &Path) -> io::Result<String> {
    let directory = source_root(root)?;
    Ok(scope_id(&fs::fstat(directory.fd()?)?))
}

pub fn answer(root: &Path, scope: &str, question: &str) -> io::Result<Answer> {
    SourceIndex::new(root, scope).answer(question)
}

/// In-memory evidence for one approved root. Each query reconciles the index
/// with the current tree and checks that files can still be opened for reading.
pub struct SourceIndex<'a> {
    root: &'a Path,
    scope: &'a str,
    files: BTreeMap<PathBuf, IndexedSource>,
    ocr_enabled: bool,
}

struct IndexedSource {
    stat: Stat,
    revision: String,
    content: Content,
    issue: Option<String>,
}

enum Content {
    Sections(Vec<Section>),
    Csv(csv::Table),
}

struct Section {
    page: Option<usize>,
    text: String,
    lower: String,
    ocr: bool,
}

impl Section {
    fn new(page: Option<usize>, text: String) -> Self {
        let lower = text.to_lowercase();
        Self {
            page,
            text,
            lower,
            ocr: false,
        }
    }
}

impl<'a> SourceIndex<'a> {
    pub fn new(root: &'a Path, scope: &'a str) -> Self {
        Self {
            root,
            scope,
            files: BTreeMap::new(),
            ocr_enabled: false,
        }
    }

    pub fn answer(&mut self, question: &str) -> io::Result<Answer> {
        self.answer_question(question, false)
    }

    /// Ask with local OCR for textless PDF pages. The page budget applies across the query.
    pub fn answer_with_ocr(&mut self, question: &str) -> io::Result<Answer> {
        if !cfg!(target_os = "macos") {
            return Err(io::Error::new(
                io::ErrorKind::Unsupported,
                "Scanned PDF recognition requires macOS.",
            ));
        }
        self.answer_question(question, true)
    }

    fn answer_question(&mut self, question: &str, recognize_scans: bool) -> io::Result<Answer> {
        let mut previous = std::mem::take(&mut self.files);
        if recognize_scans || self.ocr_enabled {
            // OCR coverage depends on this query's budget and explicit opt-in.
            previous.retain(|path, _| {
                !SourceFormat::from_path(path).is_some_and(SourceFormat::requires_page)
            });
        }
        self.ocr_enabled = recognize_scans;
        let (directory, device) = check_scope(self.root, self.scope)?;
        if question.len() > MAX_QUESTION_BYTES {
            return Err(invalid(&format!(
                "Enter a question of up to {MAX_QUESTION_BYTES} bytes."
            )));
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
        let mut scanner = Scanner {
            root: self.root,
            scope: self.scope,
            terms,
            device,
            visited: 0,
            attempted: 0,
            bytes: 0,
            ocr_remaining: recognize_scans.then_some(MAX_OCR_PAGES),
            previous,
            files: BTreeMap::new(),
            candidates: Vec::new(),
            matching_sources: Vec::new(),
            fields: BTreeMap::new(),
            answer: Answer::default(),
        };
        scanner.visit(directory, Path::new(""), 0);
        for (path, expected) in scanner.matching_sources {
            recheck_source(self.root, self.scope, &path, &expected)?;
        }
        check_scope(self.root, self.scope)?;
        scanner.answer.sufficient = scanner.candidates.first().is_some_and(|best| {
            best.relevance.matched == scanner.terms.len() && best.relevance.adds_information
        });
        scanner.answer.citations = scanner
            .candidates
            .into_iter()
            .map(|candidate| candidate.citation)
            .collect();
        scanner.answer.conflicts = scanner
            .fields
            .into_iter()
            .filter_map(|(field, value)| {
                Some(Conflict {
                    field,
                    citations: [value.citation, value.disagreement?],
                })
            })
            .collect();
        self.files = scanner.files;
        Ok(scanner.answer)
    }

    pub fn passage(&mut self, path: &Path, line: usize, revision: &str) -> io::Result<Passage> {
        self.cited_passage(path, None, line, revision)
    }

    pub fn cited_passage(
        &mut self,
        path: &Path,
        page: Option<usize>,
        line: usize,
        revision: &str,
    ) -> io::Result<Passage> {
        let result = read_passage(
            self.root,
            self.scope,
            path,
            page,
            line,
            Some(revision),
            self.files.get(path),
        );
        if result.is_err() {
            self.files.remove(path);
            if check_scope(self.root, self.scope).is_err() {
                self.files.clear();
            }
        }
        result
    }
}

/// Open a citation again under the same scope and return numbered surrounding lines.
pub fn passage(root: &Path, scope: &str, relative: &Path, line: usize) -> io::Result<Passage> {
    read_passage(root, scope, relative, None, line, None, None)
}

fn read_passage(
    root: &Path,
    scope: &str,
    relative: &Path,
    page: Option<usize>,
    line: usize,
    revision: Option<&str>,
    cached: Option<&IndexedSource>,
) -> io::Result<Passage> {
    if line == 0 {
        return Err(invalid("Choose a cited line in an authorized text source."));
    }
    let (directory, name, stat) = resolve_source(root, scope, relative)?;
    let format = SourceFormat::from_path(relative).ok_or_else(|| invalid("Unsupported source."))?;
    if format == SourceFormat::Csv && revision.is_none() {
        return Err(invalid("Open CSV rows from a current folder answer."));
    }
    let requires_page = format.requires_page();
    if page.is_some() != requires_page || page == Some(0) {
        return Err(invalid("Choose the original cited location."));
    }
    let changed = || invalid("The cited source changed. Ask again for current evidence.");
    if format == SourceFormat::Text && revision.is_some_and(|rev| rev != source_revision(&stat)) {
        return Err(changed());
    }
    let file = open_source(&directory, name, &stat).map_err(io::Error::other)?;
    let reread;
    let source = if let Some(source) = cached.filter(|source| {
        matches!(&source.content, Content::Sections(sections) if sections
            .iter()
            .any(|section| section.page == page && section.ocr))
    }) {
        // Reuse precisely the recognized text and line order from this answer only
        // after reopening the authorized file and verifying its bytes and revision.
        let bytes =
            read_snapshot(&file, &stat, format.bytes_limit(), "PDF").map_err(io::Error::other)?;
        if source.revision != snapshot_revision(&stat, &bytes) {
            return Err(changed());
        }
        source
    } else {
        reread = read_source(&directory, name, stat, file, format, &mut None)
            .map_err(io::Error::other)?;
        &reread
    };
    if revision.is_some_and(|rev| rev != source.revision) {
        return Err(changed());
    }
    let first_line = line.saturating_sub(2).max(1);
    let (text, csv, csv_header) = match &source.content {
        Content::Sections(sections) => {
            let section = sections
                .iter()
                .find(|section| section.page == page)
                .ok_or_else(|| {
                    invalid("The cited page is unavailable. Ask again for current evidence.")
                })?;
            (section.text.as_str(), None, None)
        }
        Content::Csv(table) => {
            let record = table
                .records
                .iter()
                .find(|record| record.line == line)
                .ok_or_else(|| {
                    invalid("The cited CSV row is unavailable. Ask again for current evidence.")
                })?;
            let header = table
                .records
                .first()
                .filter(|header| header.line < first_line)
                .map(|header| table.record_text(header).to_owned());
            (table.text.as_str(), Some(record.location), header)
        }
    };
    let end_line = csv.map_or(line, |row| row.end_line);
    let lines: Vec<_> = text
        .lines()
        .skip(first_line - 1)
        .take(end_line - first_line + 3)
        .map(str::to_owned)
        .collect();
    if lines.len() <= line - first_line {
        return Err(invalid(
            "The cited line no longer exists. Ask again for current evidence.",
        ));
    }
    recheck_source(root, scope, relative, &stat)?;
    check_scope(root, scope)?;
    Ok(Passage {
        page,
        line,
        first_line,
        lines,
        csv,
        csv_header,
    })
}

fn recheck_source(root: &Path, scope: &str, relative: &Path, expected: &Stat) -> io::Result<()> {
    if resolve_source(root, scope, relative)
        .is_ok_and(|(dir, name, _)| open_source(&dir, name, expected).is_ok())
    {
        Ok(())
    } else {
        Err(invalid(
            "A source is no longer available or has changed. Ask again for current evidence.",
        ))
    }
}

fn resolve_source<'a>(
    root: &Path,
    scope: &str,
    relative: &'a Path,
) -> io::Result<(Dir, &'a OsStr, Stat)> {
    let (mut directory, device) = check_scope(root, scope)?;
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
        if SourceFormat::from_path(Path::new(name)).is_none()
            || FileType::from_raw_mode(stat.st_mode) != FileType::RegularFile
        {
            break;
        }
        return Ok((directory, name, stat));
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
    exact_field: bool,
    has_field: bool,
}

struct Candidate {
    relevance: Relevance,
    citation: Citation,
}

#[derive(Clone, Copy)]
struct EvidenceLocation {
    page: Option<usize>,
    line: usize,
    ocr: bool,
    csv: Option<csv::RowLocation>,
}

struct FieldValue {
    value: String,
    citation: Citation,
    alternate_in_same_source: Option<Citation>,
    disagreement: Option<Citation>,
}

struct Scanner<'a> {
    root: &'a Path,
    scope: &'a str,
    terms: BTreeSet<&'a str>,
    device: u64,
    visited: usize,
    attempted: usize,
    bytes: u64,
    ocr_remaining: Option<usize>,
    previous: BTreeMap<PathBuf, IndexedSource>,
    files: BTreeMap<PathBuf, IndexedSource>,
    candidates: Vec<Candidate>,
    matching_sources: Vec<(PathBuf, Stat)>,
    fields: BTreeMap<String, FieldValue>,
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
            FileType::RegularFile => {
                let Some(format) = SourceFormat::from_path(path) else {
                    self.answer.skipped += 1;
                    return Ok(());
                };
                let size = stat.st_size.max(0) as u64;
                let readable_size = if size <= format.bytes_limit() as u64 {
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
                // A directory descriptor can stay open after a rename. Resolve
                // the file again from the approved path before reading its text.
                let (parent, name, current) = resolve_source(self.root, self.scope, path)?;
                if !same_file_state(&stat, &current) {
                    return Err(io::Error::other("Source changed before reading."));
                }
                let source = open_source(&parent, name, &stat).and_then(|file| {
                    if let Some(cached) = self
                        .previous
                        .remove(path)
                        .filter(|cached| same_file_state(&stat, &cached.stat))
                    {
                        return Ok(cached);
                    }
                    read_source(&parent, name, stat, file, format, &mut self.ocr_remaining)
                });
                match source {
                    Ok(source) => {
                        self.answer.read += 1;
                        if let Some(reason) = &source.issue {
                            self.answer.partial += 1;
                            self.record_issue(path, reason.clone());
                        }
                        self.collect(path, &source);
                        self.files.insert(path.to_owned(), source);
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
        self.record_issue(path, reason);
    }

    fn record_issue(&mut self, path: &Path, reason: String) {
        if self.answer.issues.len() < MAX_ISSUES {
            self.answer.issues.push(SourceIssue {
                path: path_bytes(path),
                reason,
            });
        }
    }

    fn collect<'a>(&mut self, path: &Path, source: &'a IndexedSource) {
        let mut best = None;
        let mut consider = |scanner: &mut Self,
                            location: EvidenceLocation,
                            text: &'a str,
                            lower: &str,
                            headings: &[&str],
                            single_record: bool| {
            let mut matched: BTreeSet<_> = words(lower)
                .filter(|word| scanner.terms.contains(word))
                .collect();
            let direct_match = !matched.is_empty();
            matched.extend(headings.iter().copied());
            // Headings can describe the whole table. If a query also contains
            // other terms, require some of those terms to occur in the record.
            if matched.is_empty() || (!direct_match && matched.len() != scanner.terms.len()) {
                return;
            }
            scanner.answer.matching_lines += 1;
            let field = if location.csv.is_none() {
                split_field(lower)
            } else {
                None
            };
            let informative = if location.csv.is_some() {
                // A column title alone cannot select a record from a multi-row table.
                direct_match || single_record
            } else {
                !text.trim_start().starts_with('#')
            };
            let relevance = Relevance {
                matched: matched.len(),
                adds_information: informative
                    && words(lower)
                        .any(|word| !scanner.terms.contains(word) && !is_question_word(word)),
                exact_field: field.is_some_and(|(label, _)| {
                    words(label.trim_start_matches("the ")).collect::<BTreeSet<_>>()
                        == scanner.terms
                }),
                has_field: field.is_some(),
            };
            if location.csv.is_none()
                && relevance.adds_information
                && relevance.matched == scanner.terms.len()
            {
                scanner.record_field(
                    path,
                    (location.page, location.line, location.ocr),
                    text,
                    lower,
                    &source.revision,
                );
            }
            if best
                .as_ref()
                .is_none_or(|(previous, _, _)| relevance > *previous)
            {
                best = Some((relevance, location, text));
            }
        };
        match &source.content {
            Content::Sections(sections) => {
                for section in sections {
                    for (index, (text, lower)) in
                        section.text.lines().zip(section.lower.lines()).enumerate()
                    {
                        let location = EvidenceLocation {
                            page: section.page,
                            line: index + 1,
                            ocr: section.ocr,
                            csv: None,
                        };
                        consider(self, location, text, lower, &[], false);
                    }
                }
            }
            Content::Csv(table) => {
                let heading_matches: Vec<BTreeSet<_>> = table
                    .headers
                    .iter()
                    .map(|heading| {
                        words(heading)
                            .filter(|word| self.terms.contains(word))
                            .collect()
                    })
                    .collect();
                for record in table.records.iter().skip(1) {
                    let text = table.record_text(record);
                    let headings: Vec<_> = if record.populated.len() == heading_matches.len() {
                        heading_matches
                            .iter()
                            .zip(&record.populated)
                            .filter(|(_, populated)| **populated)
                            .flat_map(|(terms, _)| terms.iter().copied())
                            .collect()
                    } else {
                        Vec::new()
                    };
                    let location = EvidenceLocation {
                        page: None,
                        line: record.line,
                        ocr: false,
                        csv: Some(record.location),
                    };
                    consider(
                        self,
                        location,
                        text,
                        &text.to_lowercase(),
                        &headings,
                        table.records.len() == 2,
                    );
                }
            }
        }
        let Some((relevance, location, text)) = best else {
            return;
        };
        self.matching_sources.push((path.to_owned(), source.stat));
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
                        page: location.page,
                        ocr: location.ocr,
                        line: location.line,
                        csv: location.csv,
                        text: text.to_owned(),
                        revision: source.revision.clone(),
                    },
                },
            );
            self.candidates.truncate(MAX_CITATIONS);
        }
    }

    fn record_field(
        &mut self,
        path: &Path,
        (page, line, ocr): (Option<usize>, usize, bool),
        text: &str,
        lower: &str,
        revision: &str,
    ) {
        let lower = lower.trim_start_matches([' ', '\t', '-', '*']);
        let Some((field, value)) = split_field(lower) else {
            return;
        };
        let field_words: BTreeSet<_> = words(field).collect();
        if !self.terms.is_subset(&field_words) {
            return;
        }
        let field = words(field.trim_start_matches("the "))
            .collect::<Vec<_>>()
            .join(" ");
        if words(value).next().is_none() {
            return;
        }
        let value = value.split_whitespace().collect::<Vec<_>>().join(" ");
        let citation = || Citation {
            path: path_bytes(path),
            page,
            ocr,
            line,
            csv: None,
            text: text.to_owned(),
            revision: revision.to_owned(),
        };
        if let Some(previous) = self.fields.get_mut(&field) {
            if previous.disagreement.is_some() {
                return;
            }
            if previous.citation.path == path.as_os_str().as_bytes() {
                if previous.value != value && previous.alternate_in_same_source.is_none() {
                    previous.alternate_in_same_source = Some(citation());
                }
            } else if previous.value != value {
                previous.disagreement = Some(citation());
            } else if let Some(alternate) = previous.alternate_in_same_source.take() {
                // This file confirms the first value, so it disagrees with the alternate.
                previous.citation = citation();
                previous.disagreement = Some(alternate);
            }
        } else if self.fields.len() < MAX_CONFLICT_FIELDS {
            self.fields.insert(
                field,
                FieldValue {
                    value,
                    citation: citation(),
                    alternate_in_same_source: None,
                    disagreement: None,
                },
            );
        } else {
            self.answer.conflicts_limited = true;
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

fn open_source(directory: &Dir, name: &OsStr, expected: &Stat) -> Result<File, String> {
    if FileType::from_raw_mode(expected.st_mode) != FileType::RegularFile {
        return Err("Expected a regular text file.".into());
    }
    let parent = directory.fd().map_err(read_error)?;
    let flags = OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC;
    let file = fs::openat(parent, name, flags, Mode::empty()).map_err(read_error)?;
    if !same_file_state(expected, &fs::fstat(&file).map_err(read_error)?) {
        return Err("Source changed before reading.".into());
    }
    Ok(File::from(file))
}

fn read_source(
    directory: &Dir,
    name: &OsStr,
    stat: Stat,
    file: File,
    format: SourceFormat,
    _ocr_remaining: &mut Option<usize>,
) -> Result<IndexedSource, String> {
    if !same_file_state(&stat, &fs::fstat(&file).map_err(read_error)?) {
        return Err("Source changed before reading.".into());
    }
    let source = match format {
        SourceFormat::Text => {
            let metadata = file.metadata().map_err(read_error)?;
            let text = read_open_text(file, &metadata, &AtomicBool::new(false))?;
            IndexedSource {
                stat,
                revision: source_revision(&stat),
                content: Content::Sections(vec![Section::new(None, text)]),
                issue: None,
            }
        }
        SourceFormat::Csv => {
            let bytes = read_snapshot(&file, &stat, format.bytes_limit(), "CSV")?;
            let (table, issue) = csv::read(&bytes)?;
            IndexedSource {
                stat,
                revision: snapshot_revision(&stat, &bytes),
                issue,
                content: Content::Csv(table),
            }
        }
        SourceFormat::Docx => {
            let bytes = read_snapshot(&file, &stat, format.bytes_limit(), "Word document")?;
            let extracted = docx::extract(&bytes)?;
            IndexedSource {
                stat,
                revision: snapshot_revision(&stat, &bytes),
                content: Content::Sections(vec![Section::new(None, extracted.text)]),
                issue: extracted.issue,
            }
        }
        SourceFormat::Odt => {
            let bytes = read_snapshot(&file, &stat, format.bytes_limit(), "OpenDocument Text")?;
            let (text, issue) = odt::extract(&bytes)?;
            IndexedSource {
                stat,
                revision: snapshot_revision(&stat, &bytes),
                content: Content::Sections(vec![Section::new(None, text)]),
                issue,
            }
        }
        #[cfg(target_os = "macos")]
        SourceFormat::Pdf => {
            let bytes = read_snapshot(&file, &stat, format.bytes_limit(), "PDF")?;
            let extracted = pdf::extract(&bytes, _ocr_remaining)?;
            IndexedSource {
                stat,
                revision: snapshot_revision(&stat, &bytes),
                content: Content::Sections(
                    extracted
                        .pages
                        .into_iter()
                        .map(|(page, text, ocr)| Section {
                            ocr,
                            ..Section::new(Some(page), text)
                        })
                        .collect(),
                ),
                issue: extracted.issue,
            }
        }
    };
    let parent = directory.fd().map_err(read_error)?;
    let current = fs::statat(parent, name, AtFlags::SYMLINK_NOFOLLOW).map_err(read_error)?;
    if !same_file_state(&stat, &current) {
        return Err("Source changed while reading.".into());
    }
    Ok(source)
}

pub(crate) fn read_snapshot(
    file: &File,
    stat: &Stat,
    limit: usize,
    kind: &str,
) -> Result<Vec<u8>, String> {
    let size = stat.st_size.max(0) as usize;
    if size > limit {
        return Err(format!("{kind} exceeds the {limit}-byte limit."));
    }
    let mut bytes = Vec::with_capacity(size);
    file.take(size as u64 + 1)
        .read_to_end(&mut bytes)
        .map_err(read_error)?;
    if bytes.len() != size || !same_file_state(stat, &fs::fstat(file).map_err(read_error)?) {
        return Err("Source changed while reading.".into());
    }
    Ok(bytes)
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

fn snapshot_revision(stat: &Stat, bytes: &[u8]) -> String {
    format!("{}:{:x}", source_revision(stat), Sha256::digest(bytes))
}

fn source_revision(stat: &Stat) -> String {
    format!(
        "{}:{}:{}:{}:{}:{}",
        scope_id(stat),
        stat.st_size,
        stat.st_mtime,
        stat.st_mtime_nsec,
        stat.st_ctime,
        stat.st_ctime_nsec
    )
}

fn split_field(text: &str) -> Option<(&str, &str)> {
    [text.split_once(':'), text.split_once(" is ")]
        .into_iter()
        .flatten()
        .min_by_key(|(field, _)| field.len())
}

fn path_bytes(path: &Path) -> Vec<u8> {
    path.as_os_str().as_bytes().to_vec()
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum SourceFormat {
    Text,
    Csv,
    Docx,
    Odt,
    #[cfg(target_os = "macos")]
    Pdf,
}

impl SourceFormat {
    fn from_path(path: &Path) -> Option<Self> {
        let ext = path.extension()?.to_str()?;
        #[cfg(target_os = "macos")]
        if ext.eq_ignore_ascii_case("pdf") {
            return Some(Self::Pdf);
        }
        if ext.eq_ignore_ascii_case("docx") {
            return Some(Self::Docx);
        }
        if ext.eq_ignore_ascii_case("odt") {
            return Some(Self::Odt);
        }
        if ext.eq_ignore_ascii_case("csv") {
            return Some(Self::Csv);
        }
        ["md", "markdown", "txt"]
            .iter()
            .any(|allowed| ext.eq_ignore_ascii_case(allowed))
            .then_some(Self::Text)
    }

    fn bytes_limit(self) -> usize {
        match self {
            Self::Text => MAX_FILE_BYTES,
            Self::Csv => csv::MAX_BYTES,
            Self::Docx => docx::MAX_DOCX_BYTES,
            Self::Odt => odt::MAX_ODT_BYTES,
            #[cfg(target_os = "macos")]
            Self::Pdf => pdf::MAX_PDF_BYTES,
        }
    }

    fn requires_page(self) -> bool {
        match self {
            Self::Text | Self::Csv | Self::Docx | Self::Odt => false,
            #[cfg(target_os = "macos")]
            Self::Pdf => true,
        }
    }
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
