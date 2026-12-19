//! Portable filesystem operations for PairFinder.

pub mod mcp;
#[cfg(unix)]
mod mcp_server;

use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::time::SystemTime;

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
