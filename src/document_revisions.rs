//! Suggest document families from filenames and metadata in one local folder.

use crate::folder_query::sources::{docx, read_snapshot};
use crate::spring_cleaning::{open_local_root, PreviewStamp, RootIdentity};
use crate::text_diff::{align, check_text_lines, DiffSide, SkippedInput, TextDiff};
use rustix::fd::OwnedFd;
use rustix::fs::{self, Access, AtFlags, Dir, FileType, Mode, OFlags, Stat};
use serde::{Deserialize, Serialize};
use std::{
    collections::BTreeMap,
    ffi::OsStr,
    fs::File,
    io,
    os::unix::ffi::OsStrExt,
    path::{Path, PathBuf},
    sync::atomic::AtomicBool,
};

const MAX_ENTRIES: usize = 1_000;

#[derive(Serialize)]
pub struct Review {
    root_identity: RootIdentity,
    entries_scanned: usize,
    limited: bool,
    skipped: usize,
    groups: Vec<Group>,
}

#[derive(Serialize)]
struct Group {
    name_stem: String,
    history: &'static str,
    keep_signed_and_editable: bool,
    ordering_conflict: bool,
    versions: Vec<Version>,
}

#[derive(Serialize)]
struct Version {
    name: String,
    role: Role,
    markers: Vec<String>,
    version: Option<u32>,
    modified: i64,
    size: u64,
    preview_stamp: PreviewStamp,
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
    let fd = open_review_root(root)?;
    let root_stat = fs::fstat(&fd)?;
    let mut directory = Dir::read_from(&fd)?;
    let mut report = Review {
        root_identity: RootIdentity::from_stat(&root_stat),
        entries_scanned: 0,
        limited: false,
        skipped: 0,
        groups: Vec::new(),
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
            name: name.to_owned(),
            role,
            markers,
            version,
            modified: stat.st_mtime as i64,
            size: stat.st_size as u64,
            preview_stamp: PreviewStamp::from_stat(&stat),
        });
    }
    report.groups = families
        .into_iter()
        .filter(|(_, versions)| versions.len() >= 2)
        .map(|(name_stem, versions)| group(name_stem, versions))
        .collect();
    Ok(report)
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
pub struct WordPair {
    root_identity: RootIdentity,
    left: ReviewedWord,
    right: ReviewedWord,
}

#[derive(Deserialize)]
struct ReviewedWord {
    name: String,
    size: u64,
    preview_stamp: PreviewStamp,
}

#[derive(Serialize)]
pub struct WordDiff {
    #[serde(flatten)]
    diff: TextDiff,
    left_issue: Option<String>,
    right_issue: Option<String>,
}

/// Compare the extracted body text of two selected DOCX entries from a local review.
/// The recorded metadata binds each read to the reviewed revision.
pub fn compare_word(root: &Path, pair: &WordPair) -> io::Result<WordDiff> {
    let root_changed = || io::Error::other("The original folder changed. Review it again.");
    let folder = open_review_root(root)?;
    let root_stat = fs::fstat(&folder)?;
    if RootIdentity::from_stat(&root_stat) != pair.root_identity {
        return Err(root_changed());
    }

    let cancel = AtomicBool::new(false);
    let read = |entry: &ReviewedWord| {
        let extracted = read_word(&folder, &root_stat, entry)?;
        check_text_lines(&extracted.text, &cancel)?;
        Ok::<_, String>(extracted)
    };
    let left = read(&pair.left);
    let right = read(&pair.right);
    if RootIdentity::from_stat(&fs::fstat(open_review_root(root)?)?) != pair.root_identity {
        return Err(root_changed());
    }

    match (left, right) {
        (Ok(left), Ok(right)) => Ok(WordDiff {
            diff: align(&left.text, &right.text, &cancel),
            left_issue: left.issue,
            right_issue: right.issue,
        }),
        (left, right) => {
            let inputs = [(DiffSide::Left, left.err()), (DiffSide::Right, right.err())]
                .into_iter()
                .filter_map(|(side, reason)| reason.map(|reason| SkippedInput { side, reason }))
                .collect();
            Ok(WordDiff {
                diff: TextDiff::Skipped { inputs },
                left_issue: None,
                right_issue: None,
            })
        }
    }
}

fn read_word(
    folder: &OwnedFd,
    root: &Stat,
    entry: &ReviewedWord,
) -> Result<docx::ExtractedDocx, String> {
    let path = Path::new(&entry.name);
    if path.file_name() != Some(path.as_os_str())
        || entry.name.starts_with('.')
        || !path
            .extension()
            .is_some_and(|extension| extension.eq_ignore_ascii_case("docx"))
    {
        return Err("Select a Word document from the reviewed folder.".into());
    }

    let changed = "The original changed or is unavailable. Review the folder again.";
    let check = |stat: &Stat| {
        if FileType::from_raw_mode(stat.st_mode) != FileType::RegularFile
            || stat.st_dev != root.st_dev
            || stat.st_size as u64 != entry.size
            || PreviewStamp::from_stat(stat) != entry.preview_stamp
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
    if crate::is_finder_alias(&file).map_err(|_| "Could not inspect the Word document.")? {
        return Err("Select an original Word document instead of a Finder alias.".into());
    }
    let bytes = read_snapshot(&file, &stat, docx::MAX_DOCX_BYTES, "Word document")?;
    let extracted = docx::extract(&bytes)?;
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

fn group(name_stem: String, mut versions: Vec<Version>) -> Group {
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
            .then(a.name.cmp(&b.name))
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
    }
}
