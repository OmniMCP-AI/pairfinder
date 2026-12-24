use super::{file_state, protect_journal_path, split_open, FileState, Identity, OperationJournal};
use crate::{CollisionPolicy, MoveOutcome};
use rustix::fs::{fstat, statat, AtFlags, FileType};
use rustix::io::Errno;
use sha2::{Digest, Sha256};
use std::fs::File;
use std::io;
use std::os::unix::ffi::OsStrExt;
use std::path::Path;

/// Identify the exact selected regular file and parent before delegation.
pub fn capture_rename_source(journal: &Path, source: &Path) -> io::Result<String> {
    protect_journal_path(journal, source)?;
    let (directory, name) = split_open(source)?;
    source_stamp(source, &directory, &file_state(&directory, name)?)
}

/// Bind a still-current source to the exact available sibling for approval.
pub fn review_rename(
    journal: &Path,
    source: &Path,
    destination: &Path,
    original: &str,
) -> io::Result<String> {
    validate_destination(source, destination)?;
    protect_journal_path(journal, source)?;
    protect_journal_path(journal, destination)?;
    let (directory, name) = split_open(source)?;
    let before = file_state(&directory, name)?;
    if source_stamp(source, &directory, &before)? != original {
        return Err(io::Error::other(
            "The selected file changed. Start a new harness review.",
        ));
    }
    match statat(
        &directory,
        destination.file_name().unwrap(),
        AtFlags::SYMLINK_NOFOLLOW,
    ) {
        Err(Errno::NOENT) => Ok(review_stamp(original, destination)),
        Ok(_) => Err(io::Error::new(
            io::ErrorKind::AlreadyExists,
            "The proposed destination is already in use.",
        )),
        Err(error) => Err(error.into()),
    }
}

impl OperationJournal {
    /// Apply one exact rename with exclusive publication and restart-safe Undo.
    pub fn rename_reviewed(
        &self,
        source: &Path,
        destination: &Path,
        review: &str,
    ) -> io::Result<MoveOutcome> {
        validate_destination(source, destination)?;
        self.move_entry(
            source,
            destination,
            CollisionPolicy::Skip,
            FileType::RegularFile,
            Some(review),
        )
    }
}

fn validate_destination(source: &Path, destination: &Path) -> io::Result<()> {
    if !source.is_absolute()
        || source.parent() != destination.parent()
        || source == destination
        || !destination
            .file_name()
            .and_then(|name| name.to_str())
            .is_some_and(|name| {
                name.len() <= 255 && !name.contains(':') && !name.chars().any(char::is_control)
            })
    {
        return Err(io::Error::other(
            "The proposal must name a different file in the selected folder.",
        ));
    }
    Ok(())
}

pub(super) fn source_stamp(
    source: &Path,
    directory: &File,
    state: &FileState,
) -> io::Result<String> {
    let fingerprint = serde_json::to_vec(&(
        source.as_os_str().as_bytes(),
        Identity::of(&fstat(directory)?),
        state,
    ))?;
    Ok(format!("{:x}", Sha256::digest(fingerprint)))
}

pub(super) fn review_stamp(original: &str, destination: &Path) -> String {
    // The fixed-length original stamp binds the selected path, parent and file state.
    let mut hash = Sha256::new();
    hash.update(original.as_bytes());
    hash.update(destination.as_os_str().as_bytes());
    format!("{hash:x}", hash = hash.finalize())
}
