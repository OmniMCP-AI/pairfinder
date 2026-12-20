//! Read-only, same-volume usage accounting for an explicitly chosen directory.

use crate::disk_scan::ScanScope;
use rustix::fs::{self, AtFlags, Dir, FileType, Mode, OFlags};
use rustix::io::Errno;
use serde::Serialize;
use std::collections::HashSet;
use std::ffi::{OsStr, OsString};
use std::io;
use std::os::unix::ffi::{OsStrExt, OsStringExt};
use std::path::{Component, Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

const OPEN_DIRECTORY: OFlags = OFlags::RDONLY
    .union(OFlags::DIRECTORY)
    .union(OFlags::NOFOLLOW)
    .union(OFlags::CLOEXEC);
const MAX_COMPARABLE_SUBTREES: usize = 128;

#[derive(Debug, Default, Clone, Copy, Serialize)]
pub struct Totals {
    pub logical_bytes: u64,
    pub allocated_bytes: u64,
    pub files: u64,
    pub entries: u64,
    pub gaps: u64,
}

impl Totals {
    fn since(self, start: Self) -> Self {
        Self {
            logical_bytes: self.logical_bytes - start.logical_bytes,
            allocated_bytes: self.allocated_bytes - start.allocated_bytes,
            files: self.files - start.files,
            entries: self.entries - start.entries,
            gaps: self.gaps - start.gaps,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum EntryKind {
    Directory,
    File,
    Symlink,
    Other,
    Unavailable,
}

#[derive(Debug, Clone, Serialize)]
pub struct Entry {
    pub name: Vec<u8>,
    pub kind: EntryKind,
    pub totals: Totals,
    pub complete: bool,
}

#[derive(Debug, Serialize)]
pub struct Gap {
    pub path: Vec<u8>,
    pub message: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum ScanStatus {
    Complete,
    Partial,
    Cancelled,
}

#[derive(Debug, Serialize)]
pub struct Summary {
    pub status: ScanStatus,
    pub totals: Totals,
    #[serde(skip_serializing_if = "Option::is_none")]
    local_root: Option<LocalRoot>,
    #[serde(skip_serializing_if = "Option::is_none")]
    subtrees: Option<Vec<Subtree>>,
}

#[derive(Debug, PartialEq, Eq, Serialize)]
struct LocalRoot {
    #[serde(flatten)]
    folder: FolderIdentity,
    #[serde(skip_serializing_if = "Option::is_none")]
    volume: Option<[u32; 4]>,
}

#[derive(Debug, PartialEq, Eq, Serialize)]
struct FolderIdentity {
    device: u64,
    inode: u64,
    birth_seconds: i64,
    birth_nanoseconds: i64,
}

#[derive(Debug, Serialize)]
struct Subtree {
    name: Vec<u8>,
    identity: Option<FolderIdentity>,
    logical: u64,
    allocated: u64,
    has_hard_links: bool,
}

/// Entries are the immediate children of the scan location. A later entry
/// with the same name replaces the earlier subtotal. Gap details are sampled.
#[derive(Debug, Serialize)]
#[serde(tag = "type", content = "data", rename_all = "snake_case")]
pub enum Event<'a> {
    Progress(Totals),
    Entry { entry: &'a Entry, totals: Totals },
    Gap(&'a Gap),
    Finished(&'a Summary),
}

type FileId = (u64, u64);

fn identity(stat: &fs::Stat) -> FileId {
    (stat.st_dev as u64, stat.st_ino as u64)
}

struct Scanner<'a, F> {
    scope: ScanScope<'a>,
    limited: bool,
    emit: F,
    totals: Totals,
    seen_links: HashSet<FileId>,
    seen_dirs: HashSet<FileId>,
    hard_link_paths: u64,
    subtrees: Option<Vec<Subtree>>,
    device: u64,
    next_update: Instant,
}

/// Count regular-file data by logical bytes and filesystem-reported allocated
/// blocks. Each hard-linked file is attributed once, where first encountered.
/// Symlink targets and other mounted filesystems are outside the scan.
/// The root is the path selected by the caller. Drill components are opened
/// from that root with no symlink following and must stay on its device.
/// The scan observes a live filesystem, so its results are not a snapshot.
pub fn scan(
    root: impl AsRef<Path>,
    drill: &[OsString],
    cancel: &AtomicBool,
    emit: impl FnMut(Event<'_>) -> io::Result<()>,
) -> io::Result<Summary> {
    let root = root.as_ref();
    scan_with_directory(
        || scoped_directory(root, drill),
        drill.is_empty().then_some(root),
        ScanScope {
            cancelled: &|| cancel.load(Ordering::Relaxed),
            directory_check: None,
            max_entries: usize::MAX,
            max_depth: usize::MAX,
        },
        emit,
    )
}

#[cfg(feature = "experimental-mcp")]
pub(crate) fn scan_pinned(
    root: impl rustix::fd::AsFd,
    scope: ScanScope<'_>,
    emit: impl FnMut(Event<'_>) -> io::Result<()>,
) -> io::Result<Summary> {
    scan_with_directory(
        || Ok((Dir::read_from(&root)?, fs::fstat(&root)?)),
        None,
        scope,
        emit,
    )
}

fn scan_with_directory(
    open: impl FnOnce() -> io::Result<(Dir, fs::Stat)>,
    comparison_path: Option<&Path>,
    scope: ScanScope<'_>,
    emit: impl FnMut(Event<'_>) -> io::Result<()>,
) -> io::Result<Summary> {
    let mut scanner = Scanner {
        scope,
        limited: false,
        emit,
        totals: Totals::default(),
        seen_links: HashSet::new(),
        seen_dirs: HashSet::new(),
        hard_link_paths: 0,
        subtrees: None,
        device: 0,
        next_update: Instant::now(),
    };
    let mut local_root = None;
    let mut root_stat = None;
    (scanner.emit)(Event::Progress(scanner.totals))?;
    if !scanner.cancelled() {
        match open() {
            Ok((mut directory, stat)) => {
                scanner.scope.check_directory(Path::new(""), &stat)?;
                if comparison_path.is_some() {
                    local_root = local_identity(&directory, &stat);
                    if local_root
                        .as_ref()
                        .is_some_and(|root| root.volume.is_some())
                    {
                        scanner.subtrees = Some(Vec::new());
                        root_stat = Some(stat);
                    }
                }
                let root_id = identity(&stat);
                scanner.device = root_id.0;
                scanner.seen_dirs.insert(root_id);
                scanner.scan_children(&mut directory)?;
            }
            Err(error) => scanner.gap(Path::new("."), error)?,
        }
    }
    let status = if scanner.cancelled() {
        ScanStatus::Cancelled
    } else if scanner.limited || scanner.totals.gaps > 0 {
        ScanStatus::Partial
    } else {
        ScanStatus::Complete
    };
    // A completed scan may have read the old directory through its open fd
    // after the selected path was removed, renamed or mounted over.
    let mut subtrees = None;
    let local_root = local_root.filter(|expected| {
        if status != ScanStatus::Complete {
            return false;
        }
        let Some((directory, stat)) =
            comparison_path.and_then(|path| scoped_directory(path, &[]).ok())
        else {
            return false;
        };
        if local_identity(&directory, &stat).as_ref() != Some(expected) {
            return false;
        }
        // Only attribute changes when the root's direct directory entries
        // stayed in place for this pass over the live tree.
        if root_stat.is_some_and(|before| directory_unchanged(&before, &stat)) {
            subtrees = scanner.subtrees.take();
        }
        true
    });
    let summary = Summary {
        status,
        totals: scanner.totals,
        local_root,
        subtrees,
    };
    (scanner.emit)(Event::Finished(&summary))?;
    Ok(summary)
}

#[cfg(target_os = "macos")]
fn local_identity(directory: &Dir, stat: &fs::Stat) -> Option<LocalRoot> {
    let volume = directory.statfs().ok()?;
    if volume.f_flags & (libc::MNT_LOCAL as u32) == 0 {
        return None;
    }
    Some(LocalRoot {
        folder: folder_identity(stat)?,
        volume: directory
            .fd()
            .ok()
            .and_then(|fd| crate::local_volume::uuid(fd).ok()),
    })
}

#[cfg(target_os = "macos")]
fn folder_identity(stat: &fs::Stat) -> Option<FolderIdentity> {
    if stat.st_birthtime <= 0 {
        return None;
    }
    let (device, inode) = identity(stat);
    Some(FolderIdentity {
        device,
        inode,
        birth_seconds: stat.st_birthtime,
        birth_nanoseconds: stat.st_birthtime_nsec,
    })
}

#[cfg(not(target_os = "macos"))]
fn folder_identity(_: &fs::Stat) -> Option<FolderIdentity> {
    None
}

fn directory_unchanged(before: &fs::Stat, after: &fs::Stat) -> bool {
    (
        before.st_mtime,
        before.st_mtime_nsec,
        before.st_ctime,
        before.st_ctime_nsec,
    ) == (
        after.st_mtime,
        after.st_mtime_nsec,
        after.st_ctime,
        after.st_ctime_nsec,
    )
}

#[cfg(not(target_os = "macos"))]
fn local_identity(_: &Dir, _: &fs::Stat) -> Option<LocalRoot> {
    None
}

fn scoped_directory(root: &Path, drill: &[OsString]) -> io::Result<(Dir, fs::Stat)> {
    // Strip a trailing separator or "." so the selected directory itself
    // always receives the NOFOLLOW check.
    let normalized: PathBuf = root.components().collect();
    let mut fd = fs::open(normalized, OPEN_DIRECTORY, Mode::empty())?;
    let mut stat = fs::fstat(&fd)?;
    let device = stat.st_dev;
    for name in drill {
        let mut components = Path::new(name).components();
        if components.next() != Some(Component::Normal(name)) || components.next().is_some() {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "invalid drill component",
            ));
        }
        fd = fs::openat(&fd, name, OPEN_DIRECTORY, Mode::empty())?;
        stat = fs::fstat(&fd)?;
        if stat.st_dev != device {
            return Err(io::Error::other("Folder is on a different volume"));
        }
    }
    Ok((Dir::new(fd)?, stat))
}

impl<F: FnMut(Event<'_>) -> io::Result<()>> Scanner<'_, F> {
    fn cancelled(&self) -> bool {
        (self.scope.cancelled)()
    }

    fn next_entry_available(&mut self) -> bool {
        if self.totals.entries == self.scope.max_entries as u64 {
            self.limited = true;
            return false;
        }
        true
    }

    fn gap(&mut self, path: &Path, error: impl std::fmt::Display) -> io::Result<()> {
        self.totals.gaps += 1;
        if self.totals.gaps <= 8 {
            (self.emit)(Event::Gap(&Gap {
                path: path.as_os_str().as_bytes().to_vec(),
                message: error.to_string(),
            }))?;
        }
        Ok(())
    }

    fn scan_children(&mut self, root: &mut Dir) -> io::Result<()> {
        while !self.cancelled() {
            let name = match next_name(root) {
                Some(Ok(name)) => name,
                Some(Err(error)) => return self.gap(Path::new("."), error),
                None => break,
            };
            if !self.next_entry_available() {
                break;
            }
            let start = self.totals;
            let hard_links_before = self.hard_link_paths;
            let path = PathBuf::from(&name);
            let (kind, nested) = self.inspect(root, &name, &path, 0)?;
            let mut entry = Entry {
                name: name.into_vec(),
                kind,
                totals: self.totals.since(start),
                complete: false,
            };
            self.progress(&mut entry, start)?;
            let identity = match nested {
                Some((directory, stat)) => {
                    self.scan_nested(directory, path, &mut entry, start)?;
                    folder_identity(&stat)
                }
                None => None,
            };
            entry.totals = self.totals.since(start);
            entry.complete = !self.cancelled() && !self.limited && entry.totals.gaps == 0;
            if kind == EntryKind::Directory && entry.complete {
                if let Some(subtrees) = self.subtrees.as_mut() {
                    if subtrees.len() == MAX_COMPARABLE_SUBTREES {
                        self.subtrees = None;
                    } else {
                        subtrees.push(Subtree {
                            name: entry.name.clone(),
                            identity,
                            logical: entry.totals.logical_bytes,
                            allocated: entry.totals.allocated_bytes,
                            has_hard_links: hard_links_before != self.hard_link_paths,
                        });
                    }
                }
            }
            (self.emit)(Event::Entry {
                entry: &entry,
                totals: self.totals,
            })?;
            if self.limited {
                break;
            }
        }
        Ok(())
    }

    fn scan_nested(
        &mut self,
        directory: Dir,
        path: PathBuf,
        entry: &mut Entry,
        start: Totals,
    ) -> io::Result<()> {
        let mut stack = vec![(directory, path)];
        while !self.cancelled() {
            let depth = stack.len();
            let Some((parent, parent_path)) = stack.last_mut() else {
                break;
            };
            match next_name(parent) {
                Some(Ok(name)) => {
                    if !self.next_entry_available() {
                        break;
                    }
                    let path = parent_path.join(&name);
                    if let (_, Some((child, _))) = self.inspect(parent, &name, &path, depth)? {
                        stack.push((child, path));
                    }
                    self.progress(entry, start)?;
                }
                Some(Err(error)) => {
                    self.gap(parent_path, error)?;
                    stack.pop();
                }
                None => {
                    stack.pop();
                }
            }
        }
        Ok(())
    }

    fn inspect(
        &mut self,
        parent: &Dir,
        name: &OsStr,
        path: &Path,
        depth: usize,
    ) -> io::Result<(EntryKind, Option<(Dir, fs::Stat)>)> {
        self.totals.entries += 1;
        let stat = match parent
            .fd()
            .and_then(|fd| fs::statat(fd, name, AtFlags::SYMLINK_NOFOLLOW))
        {
            Ok(stat) => stat,
            Err(error) => {
                self.gap(path, error)?;
                return Ok((EntryKind::Unavailable, None));
            }
        };
        let id = identity(&stat);
        if id.0 != self.device {
            self.gap(path, "Entry is on a different volume")?;
            return Ok((EntryKind::Unavailable, None));
        }
        match FileType::from_raw_mode(stat.st_mode) {
            FileType::Directory if depth >= self.scope.max_depth => {
                self.gap(path, "Directory depth limit")?;
                Ok((EntryKind::Directory, None))
            }
            FileType::Directory => {
                let nested = self.enter(parent, name, path, id);
                match nested {
                    Ok(directory) => Ok((EntryKind::Directory, Some(directory))),
                    Err(error) => {
                        self.gap(path, error)?;
                        Ok((EntryKind::Directory, None))
                    }
                }
            }
            FileType::RegularFile => {
                self.hard_link_paths += u64::from(stat.st_nlink > 1);
                if stat.st_nlink <= 1 || self.seen_links.insert(id) {
                    self.totals.files += 1;
                    self.totals.logical_bytes = self
                        .totals
                        .logical_bytes
                        .saturating_add(stat.st_size.max(0) as u64);
                    let allocated = (stat.st_blocks.max(0) as u64).saturating_mul(512);
                    self.totals.allocated_bytes =
                        self.totals.allocated_bytes.saturating_add(allocated);
                }
                Ok((EntryKind::File, None))
            }
            FileType::Symlink => Ok((EntryKind::Symlink, None)),
            _ => Ok((EntryKind::Other, None)),
        }
    }

    fn enter(
        &mut self,
        parent: &Dir,
        name: &OsStr,
        path: &Path,
        expected: FileId,
    ) -> io::Result<(Dir, fs::Stat)> {
        let fd = fs::openat(parent.fd()?, name, OPEN_DIRECTORY, Mode::empty())?;
        let stat = fs::fstat(&fd)?;
        let id = identity(&stat);
        if id != expected {
            return Err(io::Error::other("Directory changed during scan"));
        }
        self.scope.check_directory(path, &stat)?;
        if !self.seen_dirs.insert(id) {
            return Err(io::Error::other("Directory already visited"));
        }
        Ok((Dir::new(fd)?, stat))
    }

    fn progress(&mut self, entry: &mut Entry, start: Totals) -> io::Result<()> {
        let now = Instant::now();
        if now >= self.next_update {
            self.next_update = now + Duration::from_millis(150);
            entry.totals = self.totals.since(start);
            (self.emit)(Event::Entry {
                entry,
                totals: self.totals,
            })?;
            (self.emit)(Event::Progress(self.totals))?;
        }
        Ok(())
    }
}

fn next_name(directory: &mut Dir) -> Option<Result<OsString, Errno>> {
    for entry in directory.by_ref() {
        match entry {
            Ok(entry) => {
                let bytes = entry.file_name().to_bytes();
                if bytes != b"." && bytes != b".." {
                    return Some(Ok(OsString::from_vec(bytes.to_vec())));
                }
            }
            Err(error) => return Some(Err(error)),
        }
    }
    None
}
