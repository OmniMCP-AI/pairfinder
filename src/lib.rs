//! Portable filesystem operations for PairFinder.

use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::time::SystemTime;

mod compare;
pub use compare::{
    compare_directories, CompareEntry, CompareError, CompareOptions, CompareResult, CompareSide,
    CompareStatus,
};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CollisionPolicy {
    Skip,
    KeepBoth,
}

#[derive(Debug, PartialEq, Eq)]
pub enum CreateOutcome {
    Created(PathBuf),
    Skipped(PathBuf),
}

/// Create an empty file without replacing an existing directory entry.
/// The caller is responsible for authorizing and protecting the destination.
/// This operation does not yet provide undo.
pub fn create_empty_file(
    path: impl AsRef<Path>,
    policy: CollisionPolicy,
) -> io::Result<CreateOutcome> {
    let path = path.as_ref();
    for number in 1..=10_000 {
        let candidate = if number == 1 {
            path.to_path_buf()
        } else {
            let stem = path.file_stem().ok_or_else(|| {
                io::Error::new(io::ErrorKind::InvalidInput, "destination has no filename")
            })?;
            let mut name = stem.to_os_string();
            name.push(format!(" ({number})"));
            if let Some(extension) = path.extension() {
                name.push(".");
                name.push(extension);
            }
            path.with_file_name(name)
        };
        match fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&candidate)
        {
            Ok(_) => return Ok(CreateOutcome::Created(candidate)),
            Err(error) if error.kind() == io::ErrorKind::AlreadyExists => {
                if policy == CollisionPolicy::Skip {
                    return Ok(CreateOutcome::Skipped(candidate));
                }
            }
            Err(error) => return Err(error),
        }
    }
    Err(io::Error::new(
        io::ErrorKind::AlreadyExists,
        "no available destination name",
    ))
}

#[derive(Debug, PartialEq, Eq)]
pub enum EntryKind {
    File,
    Directory,
    Symlink,
    Other,
}

#[derive(Debug)]
pub struct EntryMetadata {
    pub kind: EntryKind,
    pub size: u64,
    pub modified: SystemTime,
}

#[derive(Debug)]
pub struct Entry {
    pub path: PathBuf,
    /// A failed metadata lookup is retained with the entry's path.
    pub metadata: io::Result<EntryMetadata>,
}

/// List direct children in native filename order. Directory read errors are returned;
/// individual metadata errors remain attached to their entries. Symlinks are not followed.
pub fn list_directory(path: impl AsRef<Path>) -> io::Result<Vec<Entry>> {
    let mut entries = Vec::new();
    for entry in fs::read_dir(path)? {
        let entry = entry?;
        let path = entry.path();
        let metadata = fs::symlink_metadata(&path).and_then(|metadata| {
            let file_type = metadata.file_type();
            Ok(EntryMetadata {
                kind: if file_type.is_file() {
                    EntryKind::File
                } else if file_type.is_dir() {
                    EntryKind::Directory
                } else if file_type.is_symlink() {
                    EntryKind::Symlink
                } else {
                    EntryKind::Other
                },
                size: metadata.len(),
                modified: metadata.modified()?,
            })
        });
        entries.push(Entry { path, metadata });
    }
    entries.sort_by(|a, b| a.path.file_name().cmp(&b.path.file_name()));
    Ok(entries)
}
