use crate::CollisionPolicy;
use std::io;
use std::path::{Path, PathBuf};

#[cfg(any(target_os = "macos", target_os = "linux"))]
use rustix::fs::{open, renameat_with, statat, AtFlags, FileType, Mode, OFlags, RenameFlags, Stat};
#[cfg(any(target_os = "macos", target_os = "linux"))]
use rustix::io::Errno;
#[cfg(any(target_os = "macos", target_os = "linux"))]
use std::{ffi::OsStr, os::fd::OwnedFd};

#[derive(Debug, PartialEq, Eq)]
pub enum MoveOutcome {
    Moved(PathBuf),
    Skipped(PathBuf),
}

/// Move or rename a local entry on the same filesystem without replacing an entry.
/// Supported sources are regular files, directories and symlinks. A symlink is
/// moved as an entry, and its stored target is preserved. The filesystem must
/// support exclusive rename. A destination naming the source inode is rejected.
///
/// The caller must authorize both paths after resolving their parent directories,
/// exclude protected locations, and keep the paths under its control during the
/// operation. This is a manual operation and provides no journal or undo.
#[cfg(any(target_os = "macos", target_os = "linux"))]
pub fn move_item(
    source: impl AsRef<Path>,
    destination: impl AsRef<Path>,
    policy: CollisionPolicy,
) -> io::Result<MoveOutcome> {
    let destination = destination.as_ref();
    let (source_parent, source_name) = open_parent(source.as_ref())?;
    let (destination_parent, destination_name) = open_parent(destination)?;
    let source = statat(&source_parent, source_name, AtFlags::SYMLINK_NOFOLLOW)?;
    if !matches!(
        FileType::from_raw_mode(source.st_mode),
        FileType::RegularFile | FileType::Directory | FileType::Symlink
    ) {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "source must be a regular file, directory or symlink",
        ));
    }
    for number in 1..=10_000 {
        let name = crate::candidate_path(Path::new(destination_name), number)?;
        match statat(&destination_parent, &name, AtFlags::SYMLINK_NOFOLLOW) {
            Ok(existing) if number == 1 && same_entry(&source, &existing) => {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidInput,
                    "source and destination refer to the same item",
                ));
            }
            Ok(_) => {}
            Err(Errno::NOENT) => {
                let current = statat(&source_parent, source_name, AtFlags::SYMLINK_NOFOLLOW)?;
                if !same_entry(&source, &current) {
                    return Err(io::Error::other("source changed while moving"));
                }
                match renameat_with(
                    &source_parent,
                    source_name,
                    &destination_parent,
                    &name,
                    RenameFlags::NOREPLACE,
                ) {
                    Ok(()) => return Ok(MoveOutcome::Moved(destination.with_file_name(name))),
                    Err(Errno::EXIST) => {}
                    Err(error) => return Err(error.into()),
                }
            }
            Err(error) => return Err(error.into()),
        }
        if policy == CollisionPolicy::Skip {
            return Ok(MoveOutcome::Skipped(destination.to_path_buf()));
        }
    }
    Err(io::Error::new(
        io::ErrorKind::AlreadyExists,
        "no available destination name",
    ))
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
fn same_entry(left: &Stat, right: &Stat) -> bool {
    (left.st_dev, left.st_ino) == (right.st_dev, right.st_ino)
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
fn open_parent(path: &Path) -> io::Result<(OwnedFd, &OsStr)> {
    // Path::file_name normalizes trailing slashes and ".". Reject both so we
    // never rename a different entry from the one spelled by the caller.
    let leaf = path
        .as_os_str()
        .as_encoded_bytes()
        .rsplit(|&byte| byte == b'/')
        .next();
    let name = match leaf {
        Some(b"" | b"." | b"..") | None => None,
        _ => path.file_name(),
    }
    .ok_or_else(|| {
        io::Error::new(
            io::ErrorKind::InvalidInput,
            "path must end in an entry name",
        )
    })?;
    let parent = path
        .parent()
        .filter(|parent| !parent.as_os_str().is_empty())
        .unwrap_or(Path::new("."));
    #[cfg(target_os = "macos")]
    let access = OFlags::RDONLY;
    #[cfg(target_os = "linux")]
    let access = OFlags::PATH;
    let directory = open(
        parent,
        access | OFlags::DIRECTORY | OFlags::CLOEXEC,
        Mode::empty(),
    )?;
    Ok((directory, name))
}

#[cfg(not(any(target_os = "macos", target_os = "linux")))]
pub fn move_item(
    _source: impl AsRef<Path>,
    _destination: impl AsRef<Path>,
    _policy: CollisionPolicy,
) -> io::Result<MoveOutcome> {
    Err(io::Error::new(
        io::ErrorKind::Unsupported,
        "no-clobber move is not supported on this platform",
    ))
}
