//! Suggest document families in one local folder, with optional Word and PDF text evidence.

#[cfg(target_os = "macos")]
use crate::folder_query::sources::pdf;
use crate::folder_query::sources::{docx, odt, read_snapshot};
use crate::spring_cleaning::{open_local_root, PreviewStamp, RootIdentity};
use crate::text_diff::{align, check_text_lines, DiffSide, SkippedInput, TextDiff};
use rustix::fd::OwnedFd;
use rustix::fs::{self, Access, AtFlags, Dir, FileType, Mode, OFlags, Stat};
use serde::{Deserialize, Serialize};
use std::{
    collections::{hash_map::DefaultHasher, BTreeMap, HashSet},
    ffi::OsStr,
    fs::File,
    hash::{Hash, Hasher},
    io,
    os::unix::ffi::OsStrExt,
    path::{Path, PathBuf},
    sync::atomic::AtomicBool,
};

const MAX_ENTRIES: usize = 1_000;
const MAX_WORD_DOCUMENTS: usize = 48;
const MAX_PDF_DOCUMENTS: usize = 24;
const MAX_WORDS_PER_DOCUMENT: usize = 12_000;
const MIN_DISTINCT_PHRASES: usize = 12;

#[derive(Serialize)]
pub struct Review {
    root_identity: RootIdentity,
    entries_scanned: usize,
    limited: bool,
    skipped: usize,
    groups: Vec<Group>,
    #[serde(skip_serializing_if = "Option::is_none")]
    word_content: Option<ContentCoverage>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pdf_content: Option<ContentCoverage>,
}

#[derive(Serialize)]
struct Group {
    name_stem: String,
    history: &'static str,
    keep_signed_and_editable: bool,
    ordering_conflict: bool,
    versions: Vec<Version>,
    different_filename_stems: bool,
    #[serde(flatten)]
    evidence: GroupEvidence,
}

#[derive(Clone, Serialize)]
struct Version {
    #[serde(flatten)]
    original: ReviewedDocument,
    role: Role,
    markers: Vec<String>,
    version: Option<u32>,
    modified: i64,
}

#[derive(Clone, Copy, Eq, PartialEq, Ord, PartialOrd, Serialize)]
#[serde(rename_all = "snake_case")]
enum Role {
    Draft,
    Editable,
    Pdf,
    SignedCandidate,
}

/// Check only immediate entries. No document data is read during the review.
pub fn review_folder(root: &Path) -> io::Result<Review> {
    review(root, None, false)
}

#[derive(Deserialize)]
pub struct WordEvidenceScope {
    root_identity: RootIdentity,
}

/// Read DOCX body text in the folder identified by the preceding metadata review.
pub fn review_word_content(root: &Path, scope: &WordEvidenceScope) -> io::Result<Review> {
    review(root, Some(&scope.root_identity), false)
}

/// Read DOCX body text and embedded PDF text in the previously reviewed folder.
pub fn review_body_content(root: &Path, scope: &WordEvidenceScope) -> io::Result<Review> {
    review(root, Some(&scope.root_identity), true)
}

fn review(
    root: &Path,
    expected_root: Option<&RootIdentity>,
    include_pdfs: bool,
) -> io::Result<Review> {
    let fd = open_review_root(root)?;
    let root_stat = fs::fstat(&fd)?;
    let identity = RootIdentity::from_stat(&root_stat);
    if expected_root.is_some_and(|expected| *expected != identity) {
        return Err(root_changed());
    }
    let mut directory = Dir::read_from(&fd)?;
    let mut report = Review {
        root_identity: identity,
        entries_scanned: 0,
        limited: false,
        skipped: 0,
        groups: Vec::new(),
        word_content: None,
        pdf_content: None,
    };
    let mut families: BTreeMap<String, Vec<Version>> = BTreeMap::new();
    while let Some(entry) = directory.read() {
        let Ok(entry) = entry else {
            report.skipped += 1;
            break;
        };
        let name = OsStr::from_bytes(entry.file_name().to_bytes());
        if matches!(name.as_bytes(), b"." | b"..") {
            continue;
        }
        if report.entries_scanned == MAX_ENTRIES {
            report.limited = true;
            break;
        }
        report.entries_scanned += 1;
        if name.as_bytes().starts_with(b".") {
            continue;
        }
        let path = Path::new(name);
        let Some(extension) = path.extension().and_then(OsStr::to_str) else {
            continue;
        };
        let pdf = extension.eq_ignore_ascii_case("pdf");
        if !pdf
            && !matches!(
                extension.to_ascii_lowercase().as_str(),
                "docx" | "md" | "markdown" | "txt" | "rtf"
            )
        {
            continue;
        }
        let Some(name) = name.to_str() else {
            report.skipped += 1;
            continue;
        };
        let checked = fs::statat(&fd, path, AtFlags::SYMLINK_NOFOLLOW)
            .ok()
            .filter(|stat| {
                FileType::from_raw_mode(stat.st_mode) == FileType::RegularFile
                    && stat.st_dev == root_stat.st_dev
                    && fs::accessat(
                        &fd,
                        path,
                        Access::READ_OK,
                        AtFlags::EACCESS | AtFlags::SYMLINK_NOFOLLOW,
                    )
                    .is_ok()
            });
        let Some(stat) = checked else {
            report.skipped += 1;
            continue;
        };
        let stem = path.file_stem().and_then(OsStr::to_str).unwrap_or(name);
        let (key, markers, version, role) = classify(stem, pdf);
        if key.is_empty() {
            continue;
        }
        families.entry(key).or_default().push(Version {
            original: ReviewedDocument {
                name: name.to_owned(),
                size: stat.st_size as u64,
                preview_stamp: PreviewStamp::from_stat(&stat),
            },
            role,
            markers,
            version,
            modified: stat.st_mtime as i64,
        });
    }
    let mut content = ContentScan::default();
    if let Some(expected) = expected_root {
        content = scan_body_content(&fd, &root_stat, &families, include_pdfs);
        if RootIdentity::from_stat(&fs::fstat(open_review_root(root)?)?) != *expected {
            return Err(root_changed());
        }
        report.word_content = Some(content.word);
        report.pdf_content = include_pdfs.then_some(content.pdf);
    }
    report.groups = families
        .into_iter()
        .filter(|(_, versions)| versions.len() >= 2)
        .map(|(name_stem, versions)| {
            let evidence = content.same_stem.remove(&name_stem).unwrap_or_default();
            group(name_stem, versions, false, evidence)
        })
        .collect();
    report.groups.extend(content.renamed);
    Ok(report)
}

#[derive(Default, Serialize)]
struct ContentCoverage {
    analyzed: usize,
    unavailable: usize,
    over_limit: usize,
}

#[derive(Default)]
struct ContentScan {
    word: ContentCoverage,
    pdf: ContentCoverage,
    same_stem: BTreeMap<String, GroupEvidence>,
    renamed: Vec<Group>,
}

#[derive(Default, Serialize)]
struct GroupEvidence {
    #[serde(skip_serializing_if = "Vec::is_empty")]
    word_evidence: Vec<BodyEvidence>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pdf_evidence: Vec<BodyEvidence>,
}

impl GroupEvidence {
    fn add(&mut self, format: RevisionFormat, evidence: BodyEvidence) {
        match format {
            RevisionFormat::Word => self.word_evidence.push(evidence),
            RevisionFormat::Pdf => self.pdf_evidence.push(evidence),
        }
    }
}

#[derive(Serialize)]
struct BodyEvidence {
    left: String,
    right: String,
    shared_phrases: usize,
    overlap_percent: usize,
    relationship: BodyRelationship,
}

#[derive(PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
enum BodyRelationship {
    Similar,
    LittleOverlap,
    Uncertain,
}

#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum RevisionFormat {
    Word,
    Pdf,
}

enum BodyFormat {
    Revision(RevisionFormat),
    OpenDocument,
}

fn scan_body_content(
    folder: &OwnedFd,
    root: &Stat,
    families: &BTreeMap<String, Vec<Version>>,
    include_pdfs: bool,
) -> ContentScan {
    let mut candidates: Vec<_> = families
        .iter()
        .flat_map(|(stem, versions)| versions.iter().map(move |version| (stem, version)))
        .filter_map(|(stem, version)| {
            let name = Path::new(&version.original.name);
            if is_word(name) {
                Some((RevisionFormat::Word, stem, version))
            } else if include_pdfs && has_extension(name, "pdf") {
                Some((RevisionFormat::Pdf, stem, version))
            } else {
                None
            }
        })
        .collect();
    candidates.sort_unstable_by(|(a, _, left), (b, _, right)| {
        a.cmp(b).then(left.original.name.cmp(&right.original.name))
    });

    let mut scan = ContentScan::default();
    let mut documents = Vec::new();
    for (format, stem, version) in candidates {
        let (coverage, limit) = match format {
            RevisionFormat::Word => (&mut scan.word, MAX_WORD_DOCUMENTS),
            RevisionFormat::Pdf => (&mut scan.pdf, MAX_PDF_DOCUMENTS),
        };
        if coverage.analyzed + coverage.unavailable == limit {
            coverage.over_limit += 1;
            continue;
        }
        let entry = &version.original;
        let phrases = read_document_at(
            folder,
            root,
            Path::new(&entry.name),
            entry.size,
            &entry.preview_stamp,
            BodyFormat::Revision(format),
        )
        .ok()
        .filter(|body| !body.body_incomplete)
        .and_then(|body| body_phrases(&body.text));
        if let Some(phrases) = phrases {
            documents.push((format, stem, version, phrases));
            coverage.analyzed += 1;
        } else {
            coverage.unavailable += 1;
        }
    }

    // DOCX files sort before PDFs, so only consider pairs with DOCX on the left.
    for (index, (_, stem, version, phrases)) in documents
        .iter()
        .take_while(|(format, ..)| *format == RevisionFormat::Word)
        .enumerate()
    {
        for (format, other_stem, other, other_phrases) in &documents[index + 1..] {
            let shared_phrases = phrases.intersection(other_phrases).count();
            let overlap_percent = 100 * shared_phrases / phrases.len().max(other_phrases.len());
            let relationship = match overlap_percent {
                65.. if shared_phrases >= MIN_DISTINCT_PHRASES => BodyRelationship::Similar,
                0..=15 => BodyRelationship::LittleOverlap,
                _ => BodyRelationship::Uncertain,
            };
            if stem != other_stem && relationship != BodyRelationship::Similar {
                continue;
            }
            let evidence = BodyEvidence {
                left: version.original.name.clone(),
                right: other.original.name.clone(),
                shared_phrases,
                overlap_percent,
                relationship,
            };
            if stem == other_stem {
                scan.same_stem
                    .entry((*stem).clone())
                    .or_default()
                    .add(*format, evidence);
            } else {
                // Evidence is pairwise, so a shared template cannot join entire filename families.
                let mut pair_evidence = GroupEvidence::default();
                pair_evidence.add(*format, evidence);
                scan.renamed.push(group(
                    format!("{stem} / {other_stem}"),
                    vec![(*version).clone(), (*other).clone()],
                    true,
                    pair_evidence,
                ));
            }
        }
    }
    scan
}

fn body_phrases(body: &str) -> Option<HashSet<u64>> {
    let words: Vec<_> = body
        .split(|character: char| !character.is_alphanumeric())
        .filter(|word| !word.is_empty())
        .take(MAX_WORDS_PER_DOCUMENT + 1)
        .map(str::to_lowercase)
        .collect();
    if words.len() > MAX_WORDS_PER_DOCUMENT {
        return None;
    }
    let phrases: HashSet<_> = words
        .windows(3)
        .map(|phrase| {
            let mut hasher = DefaultHasher::new();
            phrase.hash(&mut hasher);
            hasher.finish()
        })
        .collect();
    (phrases.len() >= MIN_DISTINCT_PHRASES).then_some(phrases)
}

fn open_review_root(root: &Path) -> io::Result<OwnedFd> {
    let root: PathBuf = root.components().collect();
    open_local_root(&root).map_err(|error| {
        if error.kind() == io::ErrorKind::Unsupported {
            io::Error::new(
                error.kind(),
                "Document revisions require a local filesystem.",
            )
        } else {
            error
        }
    })
}

#[derive(Deserialize)]
pub struct ReviewedPair {
    root_identity: RootIdentity,
    left: ReviewedDocument,
    right: ReviewedDocument,
}

pub type WordPair = ReviewedPair;

#[derive(Clone, Deserialize, Serialize)]
struct ReviewedDocument {
    name: String,
    size: u64,
    preview_stamp: PreviewStamp,
}

#[derive(Serialize)]
pub struct DocumentDiff {
    #[serde(flatten)]
    diff: TextDiff,
    left_issue: Option<String>,
    right_issue: Option<String>,
}

pub type WordDiff = DocumentDiff;

/// Compare the extracted body text of two selected DOCX entries from a local review.
/// The recorded metadata binds each read to the reviewed revision.
pub fn compare_word(root: &Path, pair: &WordPair) -> io::Result<WordDiff> {
    compare_reviewed(root, pair, false)
}

/// Compare the body text of two reviewed DOCX or PDF entries. PDFs use embedded text.
pub fn compare_reviewed_body(root: &Path, pair: &ReviewedPair) -> io::Result<DocumentDiff> {
    compare_reviewed(root, pair, true)
}

fn compare_reviewed(root: &Path, pair: &ReviewedPair, allow_pdf: bool) -> io::Result<DocumentDiff> {
    let folder = open_review_root(root)?;
    let root_stat = fs::fstat(&folder)?;
    if RootIdentity::from_stat(&root_stat) != pair.root_identity {
        return Err(root_changed());
    }

    let left = read_reviewed_document(&folder, &root_stat, &pair.left, allow_pdf);
    let right = read_reviewed_document(&folder, &root_stat, &pair.right, allow_pdf);
    if RootIdentity::from_stat(&fs::fstat(open_review_root(root)?)?) != pair.root_identity {
        return Err(root_changed());
    }
    Ok(compare_bodies(left, right))
}

/// Compare only the two explicitly selected local .docx files, with no folder scan.
pub fn compare_word_files(left: &Path, right: &Path) -> WordDiff {
    compare_selected_bodies(left, right, false)
}

/// Compare only the two explicitly selected local DOCX or ODT files, with no folder scan.
pub fn compare_document_files(left: &Path, right: &Path) -> DocumentDiff {
    compare_selected_bodies(left, right, true)
}

fn compare_selected_bodies(left: &Path, right: &Path, allow_odt: bool) -> DocumentDiff {
    compare_bodies(
        read_selected_document(left, allow_odt),
        read_selected_document(right, allow_odt),
    )
}

fn compare_bodies(
    left: Result<RevisionBody, String>,
    right: Result<RevisionBody, String>,
) -> DocumentDiff {
    let cancel = AtomicBool::new(false);
    let check = |extracted: RevisionBody| {
        check_text_lines(&extracted.text, &cancel)?;
        Ok(extracted)
    };

    match (left.and_then(check), right.and_then(check)) {
        (Ok(left), Ok(right)) => DocumentDiff {
            diff: align(&left.text, &right.text, &cancel),
            left_issue: left.issue,
            right_issue: right.issue,
        },
        (left, right) => {
            let inputs = [(DiffSide::Left, left.err()), (DiffSide::Right, right.err())]
                .into_iter()
                .filter_map(|(side, reason)| reason.map(|reason| SkippedInput { side, reason }))
                .collect();
            DocumentDiff {
                diff: TextDiff::Skipped { inputs },
                left_issue: None,
                right_issue: None,
            }
        }
    }
}

fn root_changed() -> io::Error {
    io::Error::other("The original folder changed. Review it again.")
}

fn is_word(path: &Path) -> bool {
    has_extension(path, "docx")
}

fn has_extension(path: &Path, extension: &str) -> bool {
    path.extension()
        .is_some_and(|value| value.eq_ignore_ascii_case(extension))
}

fn read_selected_document(path: &Path, allow_odt: bool) -> Result<RevisionBody, String> {
    let format = if is_word(path) {
        Some(BodyFormat::Revision(RevisionFormat::Word))
    } else if allow_odt && has_extension(path, "odt") {
        Some(BodyFormat::OpenDocument)
    } else {
        None
    };
    let (Some(parent), Some(name), Some(format)) = (path.parent(), path.file_name(), format) else {
        let reason = if allow_odt {
            "Select a Word (.docx) or OpenDocument Text (.odt) document."
        } else {
            "Select a Word document (.docx)."
        };
        return Err(reason.into());
    };
    let parent = if parent.as_os_str().is_empty() {
        Path::new(".")
    } else {
        parent
    };
    let folder = open_review_root(parent).map_err(|error| error.to_string())?;
    let root = fs::fstat(&folder).map_err(|error| error.to_string())?;
    let name = Path::new(name);
    let state = fs::statat(&folder, name, AtFlags::SYMLINK_NOFOLLOW)
        .map_err(|error| format!("The selected document is unavailable. {error}"))?;
    let extracted = read_document_at(
        &folder,
        &root,
        name,
        state.st_size as u64,
        &PreviewStamp::from_stat(&state),
        format,
    )?;
    let current = open_review_root(parent).and_then(|fd| Ok(fs::fstat(fd)?));
    if !current.is_ok_and(|stat| RootIdentity::from_stat(&stat) == RootIdentity::from_stat(&root)) {
        return Err("The selected folder changed. Select the document again.".into());
    }
    Ok(extracted)
}

fn read_reviewed_document(
    folder: &OwnedFd,
    root: &Stat,
    entry: &ReviewedDocument,
    allow_pdf: bool,
) -> Result<RevisionBody, String> {
    let path = Path::new(&entry.name);
    let format = if is_word(path) {
        Some(RevisionFormat::Word)
    } else if allow_pdf && has_extension(path, "pdf") {
        Some(RevisionFormat::Pdf)
    } else {
        None
    };
    let Some(format) = format
        .filter(|_| path.file_name() == Some(path.as_os_str()) && !entry.name.starts_with('.'))
    else {
        return Err(if allow_pdf {
            "Select a Word document (.docx) or PDF from the reviewed folder."
        } else {
            "Select a Word document from the reviewed folder."
        }
        .into());
    };
    let body = read_document_at(
        folder,
        root,
        path,
        entry.size,
        &entry.preview_stamp,
        BodyFormat::Revision(format),
    )?;
    if format == RevisionFormat::Pdf && body.body_incomplete {
        return Err("Some PDF pages could not be checked as embedded text. Use the original preview to inspect them.".into());
    }
    Ok(body)
}

struct RevisionBody {
    text: String,
    issue: Option<String>,
    body_incomplete: bool,
}

impl BodyFormat {
    fn extract(self, file: &File, stat: &Stat) -> Result<RevisionBody, String> {
        match self {
            Self::Revision(RevisionFormat::Word) => {
                let bytes = read_snapshot(file, stat, docx::MAX_DOCX_BYTES, "Word document")?;
                let extracted = docx::extract(&bytes)?;
                Ok(RevisionBody {
                    text: extracted.text,
                    issue: extracted.issue,
                    body_incomplete: extracted.body_incomplete,
                })
            }
            Self::OpenDocument => {
                let bytes = read_snapshot(file, stat, odt::MAX_ODT_BYTES, "OpenDocument Text")?;
                let (text, issue) = odt::extract(&bytes)?;
                Ok(RevisionBody {
                    text,
                    body_incomplete: issue.is_some(),
                    issue,
                })
            }
            Self::Revision(RevisionFormat::Pdf) => {
                #[cfg(target_os = "macos")]
                {
                    let bytes = read_snapshot(file, stat, pdf::MAX_PDF_BYTES, "PDF")?;
                    let extracted = pdf::extract(&bytes, &mut None)?;
                    let text = extracted
                        .pages
                        .into_iter()
                        .map(|(_, text, _)| text)
                        .collect::<Vec<_>>()
                        .join("\n");
                    Ok(RevisionBody {
                        text,
                        body_incomplete: extracted.issue.is_some(),
                        issue: extracted.issue,
                    })
                }
                #[cfg(not(target_os = "macos"))]
                Err("PDF text evidence is unavailable on this platform.".into())
            }
        }
    }
}

fn read_document_at(
    folder: &OwnedFd,
    root: &Stat,
    path: &Path,
    size: u64,
    stamp: &PreviewStamp,
    format: BodyFormat,
) -> Result<RevisionBody, String> {
    let changed = "The original changed or is unavailable. Review the folder again.";
    let check = |stat: &Stat| {
        if FileType::from_raw_mode(stat.st_mode) != FileType::RegularFile
            || stat.st_dev != root.st_dev
            || stat.st_size as u64 != size
            || &PreviewStamp::from_stat(stat) != stamp
        {
            return Err(changed.into());
        }
        #[cfg(target_os = "macos")]
        {
            const SF_DATALESS: u32 = 0x4000_0000;
            if stat.st_flags & SF_DATALESS != 0 {
                return Err("Download the original before comparing it.".into());
            }
        }
        Ok::<_, String>(())
    };
    let stat = fs::statat(folder, path, AtFlags::SYMLINK_NOFOLLOW).map_err(|_| changed)?;
    check(&stat)?;
    let flags = OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC;
    let file = File::from(fs::openat(folder, path, flags, Mode::empty()).map_err(|_| changed)?);
    check(&fs::fstat(&file).map_err(|_| changed)?)?;
    let (inspect_error, alias_error) = match format {
        BodyFormat::Revision(RevisionFormat::Word) => (
            "Could not inspect the Word document.",
            "Select an original Word document instead of a Finder alias.",
        ),
        BodyFormat::OpenDocument => (
            "Could not inspect the OpenDocument Text document.",
            "Select an original OpenDocument Text document instead of a Finder alias.",
        ),
        BodyFormat::Revision(RevisionFormat::Pdf) => (
            "Could not inspect the PDF.",
            "Select an original PDF instead of a Finder alias.",
        ),
    };
    if crate::is_finder_alias(&file).map_err(|_| inspect_error)? {
        return Err(alias_error.into());
    }
    let extracted = format.extract(&file, &stat)?;
    check(&fs::statat(folder, path, AtFlags::SYMLINK_NOFOLLOW).map_err(|_| changed)?)?;
    Ok(extracted)
}

fn classify(stem: &str, pdf: bool) -> (String, Vec<String>, Option<u32>, Role) {
    let stem = stem.to_lowercase();
    let mut parts: Vec<_> = stem
        .split(|character: char| character.is_whitespace() || matches!(character, '-' | '_' | '.'))
        .filter(|part| !part.is_empty())
        .collect();
    let mut markers = Vec::new();
    let mut version = None;
    let mut signed = false;
    let mut draft = false;
    while parts.len() > 1 {
        let last = parts[parts.len() - 1];
        match last {
            "signed" | "executed" => signed = true,
            "draft" => draft = true,
            "export" | "final" => {}
            _ => {
                let number = ["version", "rev", "v"].iter().find_map(|prefix| {
                    last.strip_prefix(prefix)
                        .and_then(|suffix| suffix.parse::<u32>().ok())
                });
                if number.is_none() || version.is_some() {
                    break;
                }
                version = number;
            }
        }
        markers.push(last.to_owned());
        parts.pop();
    }
    markers.reverse();
    let role = if signed {
        Role::SignedCandidate
    } else if pdf {
        Role::Pdf
    } else if draft || version.is_some() {
        Role::Draft
    } else {
        Role::Editable
    };
    (parts.join(" "), markers, version, role)
}

fn group(
    name_stem: String,
    mut versions: Vec<Version>,
    different_filename_stems: bool,
    evidence: GroupEvidence,
) -> Group {
    let all_numbered = versions.iter().all(|file| file.version.is_some());
    versions.sort_unstable_by(|a, b| {
        let explicit_order = if all_numbered {
            a.version.cmp(&b.version)
        } else {
            std::cmp::Ordering::Equal
        };
        explicit_order
            .then(a.role.cmp(&b.role))
            .then(
                a.version
                    .unwrap_or(u32::MAX)
                    .cmp(&b.version.unwrap_or(u32::MAX)),
            )
            .then(a.modified.cmp(&b.modified))
            .then(a.original.name.cmp(&b.original.name))
    });
    let ordering_conflict = versions.windows(2).any(|pair| {
        pair[0].modified > pair[1].modified
            || matches!((pair[0].version, pair[1].version), (Some(a), Some(b)) if a > b)
    });
    let keep_signed_and_editable = versions
        .iter()
        .any(|file| file.role == Role::SignedCandidate)
        && versions
            .iter()
            .any(|file| matches!(file.role, Role::Draft | Role::Editable));
    Group {
        name_stem,
        history: "inferred",
        keep_signed_and_editable,
        ordering_conflict,
        versions,
        different_filename_stems,
        evidence,
    }
}
