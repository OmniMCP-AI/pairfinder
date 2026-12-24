//! A read-only, deterministic Spring Cleaning preview based on local filenames and metadata.

use crate::{disk_scan::ScanScope, folder_purpose::EffectivePurpose};
use rustix::fd::OwnedFd;
use rustix::fs::{self, AtFlags, Dir, FileType, Mode, OFlags};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};
use std::ffi::OsStr;
use std::io;
use std::os::unix::ffi::OsStrExt;
use std::path::{Component, Path, PathBuf};

pub const MAX_ENTRIES: usize = 1_000;
pub const MAX_DEPTH: usize = 6;
const HANDOFF_PURPOSE: &str = "Prepare client handoffs by keeping signed records and editable sources together, with drafts set aside for review.";
pub(crate) const DIR_FLAGS: OFlags = OFlags::RDONLY
    .union(OFlags::DIRECTORY)
    .union(OFlags::NOFOLLOW)
    .union(OFlags::CLOEXEC);

#[derive(Default)]
pub struct ReviewOptions {
    pub exclusions: Vec<PathBuf>,
    pub drafts_with_customers: bool,
    pub purpose: Option<EffectivePurpose>,
    pub protected_draft_folders: BTreeSet<PathBuf>,
}

#[derive(Serialize)]
pub struct SavedPurpose {
    pub source: String,
    pub purpose: String,
}

#[derive(Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Status {
    Folder,
    Preserve,
    Missing,
    Uncertain,
    Unavailable,
    ArchiveCandidate,
    Excluded,
    Unchecked,
}

#[derive(Deserialize, PartialEq, Eq, Serialize)]
pub(crate) struct RootIdentity {
    device: u64,
    inode: u64,
}

#[derive(Clone, Deserialize, PartialEq, Eq, Serialize)]
pub(crate) struct PreviewStamp {
    inode: u64,
    modified: (i64, i64),
    changed: (i64, i64),
}

impl RootIdentity {
    pub(crate) fn from_stat(stat: &fs::Stat) -> Self {
        Self {
            device: stat.st_dev as _,
            inode: stat.st_ino as _,
        }
    }
}

impl PreviewStamp {
    pub(crate) fn from_stat(stat: &fs::Stat) -> Self {
        Self {
            inode: stat.st_ino as _,
            modified: (stat.st_mtime as _, stat.st_mtime_nsec as _),
            changed: (stat.st_ctime as _, stat.st_ctime_nsec as _),
        }
    }
}

#[derive(Serialize)]
pub struct ReviewEntry {
    pub path: Vec<String>,
    pub status: Status,
    pub directory: bool,
    pub size: Option<u64>,
    pub cleanup_eligible: bool,
    pub reason: &'static str,
    pub proposed: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    preview_stamp: Option<PreviewStamp>,
    #[serde(skip)]
    pub(crate) checked: Option<fs::Stat>,
}

#[derive(Default, Serialize)]
pub struct Review {
    pub entries: Vec<ReviewEntry>,
    pub limited: bool,
    pub saved_purpose: Option<SavedPurpose>,
    pub suggested_purpose: Option<&'static str>,
    pub purpose_evidence: Vec<Vec<String>>,
    pub purpose_error: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    root_identity: Option<RootIdentity>,
    #[serde(skip)]
    pub(crate) root_stat: Option<fs::Stat>,
    #[serde(skip)]
    pub(crate) exclusions: Vec<PathBuf>,
}

/// Inspect one user-selected directory on one filesystem. Opens only directories.
/// Selected root ancestors are resolved by the OS. Descendants are never traversed through links.
pub fn review_folder(root: &Path, options: ReviewOptions) -> io::Result<Review> {
    if options.exclusions.iter().any(|path| {
        path.as_os_str().is_empty()
            || !path
                .components()
                .all(|part| matches!(part, Component::Normal(_)))
    }) {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "Exclusions must be relative paths inside the review folder.",
        ));
    }
    let fd = open_local_root(root)?;
    review_pinned(
        &fd,
        options,
        ScanScope {
            cancelled: &|| false,
            directory_check: None,
            max_entries: MAX_ENTRIES,
            max_depth: MAX_DEPTH,
        },
    )
}

#[cfg(feature = "experimental-mcp")]
pub(crate) fn review_saved_v1(
    fd: &OwnedFd,
    scope: ScanScope<'_>,
    drafts_with_customers: bool,
) -> io::Result<Review> {
    check_local_root(fd)?;
    let options = ReviewOptions {
        drafts_with_customers,
        ..ReviewOptions::default()
    };
    review_pinned(fd, options, scope)
}

fn review_pinned(fd: &OwnedFd, options: ReviewOptions, scope: ScanScope<'_>) -> io::Result<Review> {
    let stat = fs::fstat(fd)?;
    let mut report = Review {
        root_identity: Some(RootIdentity::from_stat(&stat)),
        root_stat: Some(stat),
        ..Review::default()
    };
    scan(fd, &stat, &[], &options.exclusions, &scope, &mut report)?;
    check_cancelled(&scope)?;
    report.entries.sort_by(|a, b| a.path.cmp(&b.path));
    apply_draft_protection(&mut report.entries, &options.protected_draft_folders);
    make_plan(&mut report, &options);
    report.saved_purpose = options.purpose.map(|record| SavedPurpose {
        source: record.source.to_string_lossy().into_owned(),
        purpose: record.purpose,
    });
    report.exclusions = options.exclusions;
    Ok(report)
}

pub(crate) fn open_local_root(root: &Path) -> io::Result<OwnedFd> {
    let fd = fs::open(root, DIR_FLAGS, Mode::empty())?;
    check_local_root(&fd)?;
    Ok(fd)
}

pub(crate) fn check_local_root(_fd: &impl std::os::fd::AsFd) -> io::Result<()> {
    #[cfg(target_os = "macos")]
    {
        use std::os::fd::AsRawFd;
        let mut stat = std::mem::MaybeUninit::<libc::statfs>::uninit();
        if unsafe { libc::fstatfs(_fd.as_fd().as_raw_fd(), stat.as_mut_ptr()) } != 0 {
            return Err(io::Error::last_os_error());
        }
        if unsafe { stat.assume_init() }.f_flags & libc::MNT_LOCAL as u32 == 0 {
            return Err(io::Error::new(
                io::ErrorKind::Unsupported,
                "Spring Cleaning requires a local filesystem.",
            ));
        }
    }
    Ok(())
}

fn scan(
    fd: &OwnedFd,
    root: &fs::Stat,
    parent: &[String],
    exclusions: &[PathBuf],
    scope: &ScanScope<'_>,
    report: &mut Review,
) -> io::Result<()> {
    check_cancelled(scope)?;
    let stat = fs::fstat(fd)?;
    if stat.st_dev != root.st_dev {
        return Err(io::Error::other("filesystem changed before inspection"));
    }
    scope.check_directory(&parent.iter().collect::<PathBuf>(), &stat)?;
    let mut directory = Dir::read_from(fd)?;
    while let Some(next) = directory.read() {
        check_cancelled(scope)?;
        let record = next?;
        let bytes = record.file_name().to_bytes();
        if bytes == b"." || bytes == b".." {
            continue;
        }
        if report.entries.len() == MAX_ENTRIES.min(scope.max_entries) {
            report.limited = true;
            break;
        }
        let name = OsStr::from_bytes(bytes);
        let mut path = parent.to_vec();
        path.push(name.to_str().map(str::to_owned).unwrap_or_else(|| {
            let hex: String = bytes.iter().map(|byte| format!("{byte:02x}")).collect();
            format!("[non-UTF-8: {hex}]")
        }));
        let relative = parent.iter().collect::<PathBuf>().join(name);
        let mut entry = ReviewEntry {
            path,
            status: Status::Unchecked,
            directory: false,
            size: None,
            cleanup_eligible: false,
            reason: "The filename cannot be represented as UTF-8.",
            proposed: None,
            preview_stamp: None,
            checked: None,
        };
        if is_excluded(&relative, exclusions) {
            entry.status = Status::Excluded;
            entry.reason = "Left out of this review.";
        } else if name.to_str().is_some() {
            match fs::statat(fd, name, AtFlags::SYMLINK_NOFOLLOW) {
                Ok(stat) => {
                    entry.checked = Some(stat);
                    let kind = FileType::from_raw_mode(stat.st_mode);
                    entry.directory = kind == FileType::Directory;
                    if stat.st_dev != root.st_dev {
                        entry.reason = "On a different filesystem.";
                    } else if kind == FileType::RegularFile {
                        entry.status = Status::Uncertain;
                        entry.size = u64::try_from(stat.st_size).ok();
                        entry.cleanup_eligible = stat.st_nlink == 1;
                        #[cfg(target_os = "macos")]
                        {
                            entry.cleanup_eligible &=
                                !crate::cleaning_plan::has_protected_flags(&stat);
                        }
                        entry.preview_stamp = Some(PreviewStamp::from_stat(&stat));
                        entry.reason =
                            "The filename alone does not establish the role of this file.";
                    } else if entry.directory {
                        if entry.path.len() == MAX_DEPTH.min(scope.max_depth) {
                            report.limited = true;
                            entry.reason = "The folder is at the scan depth limit.";
                        } else {
                            entry.status = Status::Folder;
                            entry.reason = "Folder checked for names and metadata.";
                        }
                    } else {
                        entry.reason = "Links and special files are skipped.";
                    }
                }
                Err(_) => {
                    entry.status = Status::Unavailable;
                    entry.reason = "The entry's metadata could not be read.";
                }
            }
        }
        let index = report.entries.len();
        let descend = entry.status == Status::Folder;
        let path = entry.path.clone();
        report.entries.push(entry);
        if descend
            && fs::openat(fd, name, DIR_FLAGS, Mode::empty())
                .map_err(io::Error::from)
                .and_then(|child| scan(&child, root, &path, exclusions, scope, report))
                .is_err()
        {
            report.entries[index].status = Status::Unavailable;
            report.entries[index].reason = "The folder could not be fully listed.";
        }
    }
    Ok(())
}

fn check_cancelled(scope: &ScanScope<'_>) -> io::Result<()> {
    if (scope.cancelled)() {
        return Err(io::Error::new(io::ErrorKind::Interrupted, "cancelled"));
    }
    Ok(())
}

fn apply_draft_protection(entries: &mut [ReviewEntry], protected: &BTreeSet<PathBuf>) {
    if protected.is_empty() {
        return;
    }
    for entry in entries
        .iter_mut()
        .filter(|entry| entry.status == Status::Uncertain)
    {
        let Some((filename, parent)) = entry.path.split_last() else {
            continue;
        };
        let parent = parent.iter().collect::<PathBuf>();
        if is_draft(&filename.to_ascii_lowercase())
            && parent
                .ancestors()
                .any(|ancestor| protected.contains(ancestor))
        {
            entry.status = Status::Preserve;
            entry.cleanup_eligible = false;
            entry.reason = "A saved folder principle keeps this draft in place.";
        }
    }
}

fn is_draft(lower: &str) -> bool {
    lower
        .split_ascii_whitespace()
        .any(|part| part == "draft" || part.starts_with("draft."))
}

fn make_plan(report: &mut Review, options: &ReviewOptions) {
    let mut clients = BTreeMap::new();
    let mut signed = Vec::new();
    for entry in &report.entries {
        if entry.status != Status::Uncertain || entry.path.len() > 2 {
            continue;
        }
        let filename = entry.path.last().unwrap();
        if let Some(prefix) = signed_prefix(&filename.to_ascii_lowercase()) {
            let client = first_folder(entry).unwrap_or(&filename[..prefix.len()]);
            if matches!(
                Path::new(client).components().next(),
                Some(Component::Normal(_))
            ) {
                clients.insert(client.to_ascii_lowercase(), client.to_owned());
                signed.push(entry.path.clone());
            }
        }
    }

    let editable = report.entries.iter().find(|entry| {
        entry.status == Status::Uncertain
            && entry.path.len() <= 2
            && is_editable(&entry.path.last().unwrap().to_ascii_lowercase())
            && client_for(
                entry,
                &entry.path.last().unwrap().to_ascii_lowercase(),
                &clients,
            )
            .is_some()
    });
    let handoff = options
        .purpose
        .as_ref()
        .map_or(editable.is_some(), |record| {
            let purpose = record.purpose.to_ascii_lowercase();
            purpose.contains("handoff") || purpose.contains("hand-off")
        });
    if !handoff {
        return;
    }
    if options.purpose.is_none() {
        report.suggested_purpose = Some(HANDOFF_PURPOSE);
        report.purpose_evidence = signed.into_iter().take(4).collect();
        if let Some(editable) = editable {
            report.purpose_evidence.push(editable.path.clone());
        }
    }

    let mut occupied = BTreeMap::new();
    let mut nonempty = BTreeSet::new();
    for entry in &report.entries {
        occupied.insert(
            folded(&entry.path),
            (entry.path.clone(), entry.status == Status::Folder),
        );
        nonempty.insert(&entry.path[..entry.path.len() - 1]);
    }
    let empty_folders: BTreeSet<_> = report
        .entries
        .iter()
        .filter(|entry| entry.path.len() == 1 && !nonempty.contains(entry.path.as_slice()))
        .map(|entry| entry.path.clone())
        .collect();

    for entry in &mut report.entries {
        if entry.status == Status::Folder
            && !report.limited
            && empty_folders.contains(&entry.path)
            && !clients.contains_key(&entry.path[0].to_ascii_lowercase())
        {
            entry.status = Status::Missing;
            entry.reason =
                "No signed agreement was found in the checked locations for this empty folder.";
        }
        if entry.status != Status::Uncertain || entry.path.len() > 2 {
            continue;
        }
        let filename = entry.path.last().unwrap().clone();
        let lower = filename.to_ascii_lowercase();
        let Some(client) = client_for(entry, &lower, &clients) else {
            continue;
        };
        let path = if is_draft(&lower) {
            entry.status = Status::ArchiveCandidate;
            entry.reason = "The filename marks a draft. Set it aside for review.";
            if options.drafts_with_customers {
                vec![client.clone(), "Drafts".into(), filename]
            } else {
                vec!["Drafts".into(), client.clone(), filename]
            }
        } else if signed_prefix(&lower).is_some() {
            entry.status = Status::Preserve;
            entry.reason = "The filename says signed. Keep this record with its editable source.";
            vec![client.clone(), filename]
        } else if is_editable(&lower) {
            entry.status = Status::Preserve;
            entry.reason = "This file has an editable format. Keep it alongside the signed record.";
            vec![client.clone(), filename]
        } else if lower.ends_with(" approved delivery.zip") {
            entry.status = Status::Preserve;
            entry.reason = "The filename labels this as the approved delivery.";
            vec![client.clone(), filename]
        } else {
            continue;
        };
        if path == entry.path {
            continue;
        }
        let key = folded(&path);
        let conflict = occupied.contains_key(&key)
            || (1..key.len()).any(|count| {
                occupied
                    .get(&key[..count])
                    .is_some_and(|(actual, is_folder)| {
                        !is_folder || actual.as_slice() != &path[..count]
                    })
            });
        let excluded = is_excluded(&path.iter().collect::<PathBuf>(), &options.exclusions);
        if report.limited || conflict || excluded {
            entry.status = Status::Uncertain;
            entry.reason =
                "The proposed location is occupied, excluded or could not be completely checked.";
        } else {
            for count in 1..key.len() {
                occupied
                    .entry(key[..count].to_vec())
                    .or_insert_with(|| (path[..count].to_vec(), true));
            }
            occupied.insert(key, (path.clone(), false));
            entry.proposed = Some(path);
        }
    }
}

fn signed_prefix(filename: &str) -> Option<&str> {
    filename
        .strip_suffix(" signed.pdf")
        .or_else(|| filename.strip_suffix(" signed agreement.pdf"))
}

fn client_for<'a>(
    entry: &ReviewEntry,
    filename: &str,
    clients: &'a BTreeMap<String, String>,
) -> Option<&'a String> {
    if let Some(folder) = first_folder(entry) {
        return clients.get(&folder.to_ascii_lowercase());
    }
    clients
        .iter()
        .filter(|(prefix, _)| {
            filename
                .strip_prefix(prefix.as_str())
                .is_some_and(|rest| rest.starts_with(' '))
        })
        .max_by_key(|(prefix, _)| prefix.len())
        .map(|(_, client)| client)
}

fn is_editable(filename: &str) -> bool {
    [
        ".docx", ".odt", ".pages", ".xlsx", ".ods", ".pptx", ".key", ".numbers",
    ]
    .iter()
    .any(|ext| filename.ends_with(ext))
}

pub(crate) fn is_excluded(path: &Path, exclusions: &[PathBuf]) -> bool {
    exclusions.iter().any(|exclude| {
        path.starts_with(exclude)
            || (path.components().count() >= exclude.components().count()
                && path
                    .components()
                    .zip(exclude.components())
                    .all(|(a, b)| a.as_os_str().eq_ignore_ascii_case(b.as_os_str())))
    })
}

fn first_folder(entry: &ReviewEntry) -> Option<&str> {
    (entry.path.len() == 2).then(|| entry.path[0].as_str())
}

pub(crate) fn folded(path: &[String]) -> Vec<String> {
    path.iter().map(|name| name.to_lowercase()).collect()
}
