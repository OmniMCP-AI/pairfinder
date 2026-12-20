//! Portable filesystem operations for PairFinder.

#[cfg(any(target_os = "macos", target_os = "linux"))]
pub mod archive;
#[cfg(any(target_os = "macos", target_os = "linux"))]
pub mod cleaning_plan;
#[cfg(unix)]
pub mod csv;
#[cfg(unix)]
mod disk_scan;
#[cfg(unix)]
pub mod disk_usage;
#[cfg(unix)]
pub mod document_revisions;
pub mod exact_duplicates;
#[cfg(unix)]
mod field_comparison;
pub mod folder_purpose;
#[cfg(unix)]
pub mod folder_query;
pub mod free_space;
#[cfg(unix)]
pub mod json_compare;
#[cfg(target_os = "macos")]
mod local_volume;
#[cfg(feature = "experimental-mcp")]
pub mod mcp;
#[cfg(all(unix, feature = "experimental-mcp"))]
mod mcp_server;
#[cfg(any(target_os = "macos", target_os = "linux"))]
pub mod operation_journal;
#[cfg(unix)]
pub mod recovery;
#[cfg(any(target_os = "macos", target_os = "linux"))]
pub mod source_wiki;
#[cfg(unix)]
pub mod spring_cleaning;
pub mod text_diff;
pub mod text_merge;

use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::time::SystemTime;

#[cfg(unix)]
fn is_finder_alias(file: &fs::File) -> io::Result<bool> {
    #[cfg(target_os = "macos")]
    {
        use std::os::fd::AsRawFd;
        let mut info = [0u8; 32];
        // Finder marks an alias with kIsAlias (0x8000) in the FinderInfo flags.
        let count = unsafe {
            libc::fgetxattr(
                file.as_raw_fd(),
                c"com.apple.FinderInfo".as_ptr(),
                info.as_mut_ptr().cast(),
                info.len(),
                0,
                0,
            )
        };
        if count >= 0 {
            return Ok(count >= 10 && info[8] & 0x80 != 0);
        }
        let error = io::Error::last_os_error();
        match error.raw_os_error() {
            Some(libc::ENOATTR | libc::ENOTSUP) => Ok(false),
            _ => Err(error),
        }
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = file;
        Ok(false)
    }
}

fn candidate_path(path: &Path, number: usize) -> io::Result<PathBuf> {
    if number == 1 {
        return Ok(path.to_path_buf());
    }
    let stem = path.file_stem().ok_or_else(|| {
        io::Error::new(io::ErrorKind::InvalidInput, "destination has no filename")
    })?;
    let mut name = stem.to_os_string();
    name.push(format!(" ({number})"));
    if let Some(extension) = path.extension() {
        name.push(".");
        name.push(extension);
    }
    Ok(path.with_file_name(name))
}

mod compare;
#[cfg(target_os = "macos")]
pub use compare::recheck_saved_pair;
pub use compare::{
    compare_directories, review_directory_copies, CompareEntry, CompareError, CompareOptions,
    CompareResult, CompareSide, CompareStatus,
};

#[cfg(any(target_os = "macos", target_os = "linux"))]
pub mod reviewed_copy;

mod move_item;
pub use move_item::{move_item, MoveOutcome};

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
/// Use the operation journal to record an undoable creation.
pub fn create_empty_file(
    path: impl AsRef<Path>,
    policy: CollisionPolicy,
) -> io::Result<CreateOutcome> {
    create_entry(path.as_ref(), policy, |candidate| {
        fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(candidate)
            .map(drop)
    })
}

/// Create an empty folder without replacing an existing directory entry.
/// The caller is responsible for authorizing and protecting the destination.
pub fn create_folder(path: impl AsRef<Path>, policy: CollisionPolicy) -> io::Result<CreateOutcome> {
    create_entry(path.as_ref(), policy, |candidate| fs::create_dir(candidate))
}

fn create_entry(
    path: &Path,
    policy: CollisionPolicy,
    create: impl Fn(&Path) -> io::Result<()>,
) -> io::Result<CreateOutcome> {
    for number in 1..=10_000 {
        let candidate = candidate_path(path, number)?;
        match create(&candidate) {
            Ok(()) => return Ok(CreateOutcome::Created(candidate)),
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
pub enum CopyOutcome {
    Copied(PathBuf),
    Skipped(PathBuf),
}

/// A copy was cancelled before publishing its destination.
#[derive(Debug)]
pub struct CopyCancelled;

impl std::fmt::Display for CopyCancelled {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Copy cancelled.")
    }
}

impl std::error::Error for CopyCancelled {}

#[cfg(unix)]
fn check_copy_cancelled(cancelled: Option<&dyn Fn() -> bool>) -> io::Result<()> {
    if cancelled.is_some_and(|check| check()) {
        return Err(io::Error::new(io::ErrorKind::Interrupted, CopyCancelled));
    }
    Ok(())
}

/// Copy a regular file into a new entry, without replacing existing entries.
/// The caller must authorize and protect both paths. This function does not record undo.
/// macOS uses the system copy API to copy extended attributes along with the data.
/// Ownership, timestamps, and access control lists are not preserved.
/// Only Unix is supported; a source whose final component is a symlink is rejected.
/// Metadata checks detect ordinary concurrent source edits, but are not a snapshot.
/// Staging is private to the owner, but does not isolate other processes running as
/// the same user. Callers must protect the destination directory and its ancestors
/// from untrusted renames or modifications while copying. Abrupt termination may
/// leave the private staging directory behind.
#[cfg(unix)]
pub fn copy_file(
    source: impl AsRef<Path>,
    destination: impl AsRef<Path>,
    policy: CollisionPolicy,
) -> io::Result<CopyOutcome> {
    copy_file_with_cancellation(source, destination, policy, None)
}

/// Like [`copy_file`], with an optional cancellation check during private staging and
/// immediately before publication. A blocked filesystem call can delay a check.
#[cfg(unix)]
pub fn copy_file_with_cancellation(
    source: impl AsRef<Path>,
    destination: impl AsRef<Path>,
    policy: CollisionPolicy,
    cancelled: Option<&dyn Fn() -> bool>,
) -> io::Result<CopyOutcome> {
    copy_file_with_progress(source, destination, policy, cancelled, None)
}

/// Report staged data bytes and their expected total before publication.
#[cfg(unix)]
pub fn copy_file_with_progress(
    source: impl AsRef<Path>,
    destination: impl AsRef<Path>,
    policy: CollisionPolicy,
    cancelled: Option<&dyn Fn() -> bool>,
    progress: Option<&CopyProgress<'_>>,
) -> io::Result<CopyOutcome> {
    use std::os::unix::fs::{MetadataExt, PermissionsExt};
    check_copy_cancelled(cancelled)?;
    let input = open_copy_input(source.as_ref())?;
    let before = input.metadata()?;
    if !before.is_file() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "source is not a regular file",
        ));
    }
    let destination = destination.as_ref();
    if policy == CollisionPolicy::Skip {
        match fs::symlink_metadata(destination) {
            Ok(_) => return Ok(CopyOutcome::Skipped(destination.to_path_buf())),
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            Err(error) => return Err(error),
        }
    }
    let parent = destination
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or(Path::new("."));
    let staging_dir = tempfile::Builder::new()
        .permissions(fs::Permissions::from_mode(0o700))
        .tempdir_in(parent)?;
    let mut staged = tempfile::NamedTempFile::new_in(staging_dir.path())?;
    stage_copy_with_progress(&input, staged.as_file(), before.len(), cancelled, progress)?;
    let after = input.metadata()?;
    if (
        before.dev(),
        before.ino(),
        before.len(),
        before.mtime(),
        before.mtime_nsec(),
        before.ctime(),
        before.ctime_nsec(),
    ) != (
        after.dev(),
        after.ino(),
        after.len(),
        after.mtime(),
        after.mtime_nsec(),
        after.ctime(),
        after.ctime_nsec(),
    ) {
        return Err(io::Error::new(
            io::ErrorKind::Other,
            "source changed while copying",
        ));
    }
    finish_staged_file(staged.as_file(), before.mode())?;
    for number in 1..=10_000 {
        let candidate = candidate_path(destination, number)?;
        check_copy_cancelled(cancelled)?;
        match staged.persist_noclobber(&candidate) {
            Ok(_) => return Ok(CopyOutcome::Copied(candidate)),
            Err(error) if error.error.kind() == io::ErrorKind::AlreadyExists => {
                staged = error.file;
                if policy == CollisionPolicy::Skip {
                    return Ok(CopyOutcome::Skipped(candidate));
                }
            }
            Err(error) => return Err(error.error),
        }
    }
    Err(io::Error::new(
        io::ErrorKind::AlreadyExists,
        "no available destination name",
    ))
}

#[cfg(unix)]
fn open_copy_input(source: &Path) -> io::Result<fs::File> {
    use std::os::unix::fs::OpenOptionsExt;
    fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(source)
}

#[cfg(unix)]
fn stage_file_data(input: &fs::File, staged: &fs::File) -> io::Result<()> {
    stage_file_data_with_cancellation(input, staged, None)
}

#[cfg(unix)]
fn stage_file_data_with_cancellation(
    input: &fs::File,
    staged: &fs::File,
    cancelled: Option<&dyn Fn() -> bool>,
) -> io::Result<()> {
    stage_data(input, staged, cancelled, None)
}

#[cfg(unix)]
pub type CopyProgress<'a> = dyn Fn(u64, u64) -> io::Result<()> + 'a;

#[cfg(unix)]
fn stage_copy_with_progress(
    input: &fs::File,
    staged: &fs::File,
    total: u64,
    cancelled: Option<&dyn Fn() -> bool>,
    progress: Option<&CopyProgress<'_>>,
) -> io::Result<()> {
    let Some(progress) = progress else {
        return stage_file_data_with_cancellation(input, staged, cancelled);
    };
    progress(0, total)?;
    let report_partial = |bytes| {
        if (1..total).contains(&bytes) {
            progress(bytes, total)?;
        }
        Ok(())
    };
    stage_data(input, staged, cancelled, Some(&report_partial))?;
    if staged.metadata()?.len() != total {
        return Err(io::Error::other(
            "staged copy size differs from the source size",
        ));
    }
    if total != 0 {
        progress(total, total)?;
    }
    Ok(())
}

#[cfg(unix)]
fn stage_data(
    input: &fs::File,
    staged: &fs::File,
    cancelled: Option<&dyn Fn() -> bool>,
    progress: Option<&dyn Fn(u64) -> io::Result<()>>,
) -> io::Result<()> {
    check_copy_cancelled(cancelled)?;
    #[cfg(target_os = "macos")]
    macos_file_data::copy(input, staged, cancelled, progress)?;
    #[cfg(not(target_os = "macos"))]
    if cancelled.is_none() && progress.is_none() {
        io::copy(&mut &*input, &mut &*staged)?;
    } else {
        use std::io::{Read, Write};
        let mut buffer = vec![0; 128 * 1024];
        let mut input = input;
        let mut staged = staged;
        let mut copied = 0;
        loop {
            check_copy_cancelled(cancelled)?;
            match input.read(&mut buffer) {
                Ok(0) => break,
                Ok(count) => {
                    staged.write_all(&buffer[..count])?;
                    if let Some(progress) = progress {
                        copied += count as u64;
                        progress(copied)?;
                    }
                }
                Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
                Err(error) => return Err(error),
            }
        }
    }
    check_copy_cancelled(cancelled)
}

#[cfg(target_os = "macos")]
mod macos_file_data;

#[cfg(unix)]
fn finish_staged_file(staged: &fs::File, mode: u32) -> io::Result<()> {
    use std::os::unix::fs::PermissionsExt;
    staged.set_permissions(fs::Permissions::from_mode(mode & 0o777))?;
    staged.sync_all()
}

#[cfg(not(unix))]
pub fn copy_file(
    _source: impl AsRef<Path>,
    _destination: impl AsRef<Path>,
    _policy: CollisionPolicy,
) -> io::Result<CopyOutcome> {
    Err(io::Error::new(
        io::ErrorKind::Unsupported,
        "copy is not supported on this platform",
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
    visit_directory(path, |entry| {
        entries.push(entry);
        Ok(())
    })?;
    entries.sort_by(|a, b| a.path.file_name().cmp(&b.path.file_name()));
    Ok(entries)
}

pub fn visit_directory(
    path: impl AsRef<Path>,
    mut visit: impl FnMut(Entry) -> io::Result<()>,
) -> io::Result<()> {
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
        visit(Entry { path, metadata })?;
    }
    Ok(())
}
