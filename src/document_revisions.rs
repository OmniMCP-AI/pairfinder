//! Suggest document families from filenames and metadata in one local folder.

use crate::spring_cleaning::{open_local_root, PreviewStamp, RootIdentity};
use rustix::fs::{self, Access, AtFlags, Dir, FileType};
use serde::Serialize;
use std::{
    collections::BTreeMap,
    ffi::OsStr,
    io,
    os::unix::ffi::OsStrExt,
    path::{Path, PathBuf},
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
    let root: PathBuf = root.components().collect();
    let fd = open_local_root(&root).map_err(|error| {
        if error.kind() == io::ErrorKind::Unsupported {
            io::Error::new(
                error.kind(),
                "Document revisions require a local filesystem.",
            )
        } else {
            error
        }
    })?;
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
