//! Read-only, same-volume usage accounting for an explicitly chosen directory.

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
    cancel: &'a AtomicBool,
    emit: F,
    totals: Totals,
    seen_links: HashSet<FileId>,
    seen_dirs: HashSet<FileId>,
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
    let mut scanner = Scanner {
        cancel,
        emit,
        totals: Totals::default(),
        seen_links: HashSet::new(),
        seen_dirs: HashSet::new(),
        device: 0,
        next_update: Instant::now(),
    };
    (scanner.emit)(Event::Progress(scanner.totals))?;
    if !scanner.cancelled() {
        match scoped_directory(root.as_ref(), drill) {
            Ok((mut directory, root_id)) => {
                scanner.device = root_id.0;
                scanner.seen_dirs.insert(root_id);
                scanner.scan_children(&mut directory)?;
            }
            Err(error) => scanner.gap(Path::new("."), error)?,
        }
    }
    let status = if scanner.cancelled() {
        ScanStatus::Cancelled
    } else if scanner.totals.gaps > 0 {
        ScanStatus::Partial
    } else {
        ScanStatus::Complete
    };
    let summary = Summary {
        status,
        totals: scanner.totals,
    };
    (scanner.emit)(Event::Finished(&summary))?;
    Ok(summary)
}

fn scoped_directory(root: &Path, drill: &[OsString]) -> io::Result<(Dir, FileId)> {
    // Strip a trailing separator or "." so the selected directory itself
    // always receives the NOFOLLOW check.
    let normalized: PathBuf = root.components().collect();
    let mut fd = fs::open(normalized, OPEN_DIRECTORY, Mode::empty())?;
    let mut id = identity(&fs::fstat(&fd)?);
    let device = id.0;
    for name in drill {
        let mut components = Path::new(name).components();
        if components.next() != Some(Component::Normal(name)) || components.next().is_some() {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "invalid drill component",
            ));
        }
        fd = fs::openat(&fd, name, OPEN_DIRECTORY, Mode::empty())?;
        id = identity(&fs::fstat(&fd)?);
        if id.0 != device {
            return Err(io::Error::other("Folder is on a different volume"));
        }
    }
    Ok((Dir::new(fd)?, id))
}

impl<F: FnMut(Event<'_>) -> io::Result<()>> Scanner<'_, F> {
    fn cancelled(&self) -> bool {
        self.cancel.load(Ordering::Relaxed)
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
            let start = self.totals;
            let path = PathBuf::from(&name);
            let (kind, nested) = self.inspect(root, &name, &path)?;
            let mut entry = Entry {
                name: name.into_vec(),
                kind,
                totals: self.totals.since(start),
                complete: false,
            };
            self.progress(&mut entry, start)?;
            if let Some(directory) = nested {
                self.scan_nested(directory, path, &mut entry, start)?;
            }
            entry.totals = self.totals.since(start);
            entry.complete = !self.cancelled() && entry.totals.gaps == 0;
            (self.emit)(Event::Entry {
                entry: &entry,
                totals: self.totals,
            })?;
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
            let Some((parent, parent_path)) = stack.last_mut() else {
                break;
            };
            match next_name(parent) {
                Some(Ok(name)) => {
                    let path = parent_path.join(&name);
                    if let (_, Some(child)) = self.inspect(parent, &name, &path)? {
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
    ) -> io::Result<(EntryKind, Option<Dir>)> {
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
            FileType::Directory => {
                let nested = self.enter(parent, name, id);
                match nested {
                    Ok(directory) => Ok((EntryKind::Directory, Some(directory))),
                    Err(error) => {
                        self.gap(path, error)?;
                        Ok((EntryKind::Directory, None))
                    }
                }
            }
            FileType::RegularFile => {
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

    fn enter(&mut self, parent: &Dir, name: &OsStr, expected: FileId) -> io::Result<Dir> {
        let fd = fs::openat(parent.fd()?, name, OPEN_DIRECTORY, Mode::empty())?;
        let id = identity(&fs::fstat(&fd)?);
        if id != expected {
            return Err(io::Error::other("Directory changed during scan"));
        }
        if !self.seen_dirs.insert(id) {
            return Err(io::Error::other("Directory already visited"));
        }
        Ok(Dir::new(fd)?)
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
