//! Bounded questions over local metadata or explicitly authorized text sources.

pub mod sources;

use rustix::fs::{self, AtFlags, Dir, FileType, Mode, OFlags};
use serde::Serialize;
use std::ffi::OsStr;
use std::io;
use std::ops::Range;
use std::os::unix::ffi::OsStrExt;
use std::path::{Component, Path, PathBuf};

const MAX_ENTRIES: usize = 10_000;
const MAX_RESULTS: usize = 150;
const MAX_DEPTH: usize = 12;
const DIRECTORY_FLAGS: OFlags = OFlags::RDONLY
    .union(OFlags::DIRECTORY)
    .union(OFlags::NOFOLLOW)
    .union(OFlags::CLOEXEC);

#[derive(Debug, Serialize)]
pub struct FileEvidence {
    pub path: Vec<u8>,
    pub logical_bytes: u64,
    pub allocated_bytes: u64,
    pub modified: i64,
}

impl FileEvidence {
    fn new(path: &Path, stat: &fs::Stat) -> Self {
        Self {
            path: path.as_os_str().as_bytes().to_vec(),
            logical_bytes: u64::try_from(stat.st_size).unwrap_or_default(),
            allocated_bytes: u64::try_from(stat.st_blocks)
                .unwrap_or_default()
                .saturating_mul(512),
            modified: stat.st_mtime as i64,
        }
    }
}

#[derive(Debug, Default, Serialize)]
pub struct Search {
    pub files: Vec<FileEvidence>,
    pub visited: usize,
    pub unavailable: usize,
    pub skipped: usize,
    pub limited: bool,
}

/// Search the selected local tree, with no symlink traversal or content reads.
/// Like the folder browser, this observes a live tree under the caller's control.
pub fn find(root: &Path, name: &str, modified: Option<Range<i64>>) -> io::Result<Search> {
    if name.trim().is_empty()
        || name.len() > 255
        || modified.as_ref().is_some_and(|range| range.is_empty())
    {
        return Err(invalid(
            "Choose a filename fragment and a valid date range.",
        ));
    }
    let directory = open_root(root)?;
    let device = fs::fstat(directory.fd()?)?.st_dev as u64;
    let mut search = Scanner {
        name: name.to_lowercase(),
        modified,
        device,
        result: Search::default(),
    };
    search.visit(directory, Path::new(""), 0);
    search.result.files.sort_unstable_by(|left, right| {
        right
            .modified
            .cmp(&left.modified)
            .then(left.path.cmp(&right.path))
    });
    Ok(search.result)
}

/// Inspect one selected regular file directly inside the current folder.
pub fn inspect(root: &Path, name: &OsStr) -> io::Result<FileEvidence> {
    let child = Path::new(name);
    if !matches!(child.components().next(), Some(Component::Normal(part)) if part == name) {
        return Err(invalid("Select one file in the current folder."));
    }
    let directory = open_root(root)?;
    let stat = fs::statat(directory.fd()?, name, AtFlags::SYMLINK_NOFOLLOW)?;
    if FileType::from_raw_mode(stat.st_mode) != FileType::RegularFile
        || stat.st_dev != fs::fstat(directory.fd()?)?.st_dev
    {
        return Err(invalid("Select a regular file on this volume."));
    }
    Ok(FileEvidence::new(child, &stat))
}

fn open_root(path: &Path) -> io::Result<Dir> {
    let path: PathBuf = path.components().collect();
    let directory = fs::open(path, DIRECTORY_FLAGS, Mode::empty())?;
    #[cfg(target_os = "macos")]
    if fs::fstatfs(&directory)?.f_flags & libc::MNT_LOCAL as u32 == 0 {
        return Err(invalid("Folder questions require a local volume."));
    }
    Ok(Dir::new(directory)?)
}

fn invalid(message: &str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidInput, message)
}

struct Scanner {
    name: String,
    modified: Option<Range<i64>>,
    device: u64,
    result: Search,
}

impl Scanner {
    fn visit(&mut self, mut directory: Dir, parent: &Path, depth: usize) {
        while let Some(entry) = directory.read() {
            let Ok(entry) = entry else {
                self.result.unavailable += 1;
                return;
            };
            let name = entry.file_name().to_bytes();
            if matches!(name, b"." | b"..") {
                continue;
            }
            if self.result.visited == MAX_ENTRIES || self.result.files.len() == MAX_RESULTS {
                self.result.limited = true;
                return;
            }
            self.result.visited += 1;
            let name = OsStr::from_bytes(name);
            if self.inspect_entry(&directory, parent, name, depth).is_err() {
                self.result.unavailable += 1;
            }
        }
    }

    fn inspect_entry(
        &mut self,
        directory: &Dir,
        parent: &Path,
        name: &OsStr,
        depth: usize,
    ) -> io::Result<()> {
        let stat = fs::statat(directory.fd()?, name, AtFlags::SYMLINK_NOFOLLOW)?;
        if stat.st_dev as u64 != self.device {
            self.result.skipped += 1;
            return Ok(());
        }
        match FileType::from_raw_mode(stat.st_mode) {
            FileType::Directory if depth == MAX_DEPTH => self.result.skipped += 1,
            FileType::Directory => {
                let child = fs::openat(directory.fd()?, name, DIRECTORY_FLAGS, Mode::empty())?;
                let child_stat = fs::fstat(&child)?;
                if (stat.st_dev, stat.st_ino) != (child_stat.st_dev, child_stat.st_ino) {
                    return Err(io::Error::other("Folder changed during search."));
                }
                self.visit(Dir::new(child)?, &parent.join(name), depth + 1);
            }
            FileType::RegularFile => {
                if name.to_string_lossy().to_lowercase().contains(&self.name)
                    && self
                        .modified
                        .as_ref()
                        .is_none_or(|range| range.contains(&(stat.st_mtime as i64)))
                {
                    self.result
                        .files
                        .push(FileEvidence::new(&parent.join(name), &stat));
                }
            }
            _ => self.result.skipped += 1,
        }
        Ok(())
    }
}
