use super::{
    check_directory, entry_state, publish_copy, split_open, FileState, Identity, OperationJournal,
    StagedCopy,
};
use crate::recovery::{mounts::reject_mounts_in, open_dir, private_directory_metadata};
use crate::{
    check_copy_cancelled, finish_staged_file, stage_file_data_with_cancellation, CollisionPolicy,
    CopyOutcome,
};
use rustix::fs::{
    fchmod, fstat, mkdirat, openat, readlinkat, statat, symlinkat, AtFlags, Dir, FileType, Mode,
    OFlags,
};
use rustix::io::Errno;
use sha2::{Digest, Sha256};
use std::ffi::CStr;
use std::fs::{File, Permissions};
use std::io;
use std::os::fd::AsFd;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;

impl OperationJournal {
    /// Copy a folder and record the published tree for undo in same-volume Recovery.
    pub fn copy_folder(
        &self,
        source: &Path,
        destination: &Path,
        policy: CollisionPolicy,
    ) -> io::Result<CopyOutcome> {
        self.copy_folder_with_cancellation(source, destination, policy, None)
    }

    /// Copy a folder, checking for cancellation during staging and before publication.
    /// Once published, finish recording Undo and report the actual result.
    pub fn copy_folder_with_cancellation(
        &self,
        source: &Path,
        destination: &Path,
        policy: CollisionPolicy,
        cancelled: Option<&dyn Fn() -> bool>,
    ) -> io::Result<CopyOutcome> {
        check_copy_cancelled(cancelled)?;
        self.protect(source)?;
        self.protect(destination)?;
        copy(Some(self), source, destination, policy, cancelled)
    }
}

/// Copy a local folder without replacing an existing entry or recording undo.
///
/// Callers authorize the canonical paths and control their parents during the operation.
/// Symlinks inside the folder are copied as links. Special files and mounted volumes are
/// rejected. Hard-linked files are copied independently. The new directories are accessible
/// to their owner. Directory ACLs, extended attributes, and timestamps are not copied.
/// An abrupt process exit during staging can leave an owner-private scratch folder behind.
pub fn copy_folder(
    source: &Path,
    destination: &Path,
    policy: CollisionPolicy,
) -> io::Result<CopyOutcome> {
    copy_folder_with_cancellation(source, destination, policy, None)
}

/// Like [`copy_folder`], with an optional cancellation check during private staging and
/// immediately before publication. A blocked filesystem call can delay a check.
pub fn copy_folder_with_cancellation(
    source: &Path,
    destination: &Path,
    policy: CollisionPolicy,
    cancelled: Option<&dyn Fn() -> bool>,
) -> io::Result<CopyOutcome> {
    copy(None, source, destination, policy, cancelled)
}

fn copy(
    journal: Option<&OperationJournal>,
    source: &Path,
    destination: &Path,
    policy: CollisionPolicy,
    cancelled: Option<&dyn Fn() -> bool>,
) -> io::Result<CopyOutcome> {
    check_copy_cancelled(cancelled)?;
    let input = open_dir(source)?;
    let (parent, name) = split_open(destination)?;
    let before = FileState::metadata(&fstat(&input)?);
    check_parent(&parent, &before.identity)?;
    if policy == CollisionPolicy::Skip {
        match statat(&parent, name, AtFlags::SYMLINK_NOFOLLOW) {
            Ok(_) => return Ok(CopyOutcome::Skipped(destination.to_path_buf())),
            Err(Errno::NOENT) => {}
            Err(error) => return Err(error.into()),
        }
    }
    reject_mounts_in(&source.canonicalize()?)?;
    let parent_path = destination.parent().unwrap();
    let parent_identity = Identity::of(&fstat(&parent)?);
    let stage = tempfile::Builder::new()
        .prefix(".pairfinder-folder-copy-")
        .permissions(Permissions::from_mode(0o700))
        .tempdir_in(parent_path)?;
    let stage_dir = open_dir(stage.path())?;
    private_directory_metadata(&stage_dir)?;
    let data = make_directory(&stage_dir, c"data")?;
    let source_tree = inspect(&input, Some(&data), &before, &mut Vec::new(), cancelled)?;
    if source_tree != tree_state_with_cancellation(&input, cancelled)?
        || before != entry_state_at_path(source)?
    {
        return Err(io::Error::other("source folder changed while copying"));
    }
    reject_mounts_in(&source.canonicalize()?)?;
    check_directory(parent_path, &parent_identity)?;
    check_parent(&parent, &before.identity)?;
    let staged = StagedCopy {
        directory: stage_dir.as_fd(),
        entry: FileState::metadata(&fstat(&data)?),
        tree: journal
            .map(|_| tree_state_with_cancellation(&data, cancelled))
            .transpose()?,
        revalidate: None,
    };
    publish_copy(
        journal,
        source,
        destination,
        policy,
        &parent,
        staged,
        cancelled,
    )
}

fn entry_state_at_path(path: &Path) -> io::Result<FileState> {
    let (parent, name) = split_open(path)?;
    entry_state(&parent, name)
}

fn check_parent(parent: &File, source: &Identity) -> io::Result<()> {
    let mut current = parent.try_clone()?;
    let mut seen = Vec::new();
    loop {
        let identity = Identity::of(&fstat(&current)?);
        if &identity == source {
            return Err(io::Error::other("destination is inside the source folder"));
        }
        if seen.contains(&identity) {
            return Err(io::Error::other(
                "destination folder ancestors form a cycle",
            ));
        }
        let above = open_directory(&current, c"..")?;
        if identity == Identity::of(&fstat(&above)?) {
            return Ok(());
        }
        seen.push(identity);
        current = above;
    }
}

fn open_directory(parent: &File, name: &CStr) -> io::Result<File> {
    Ok(openat(
        parent,
        name,
        OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
        Mode::empty(),
    )?
    .into())
}

fn make_directory(parent: &File, name: &CStr) -> io::Result<File> {
    mkdirat(parent, name, Mode::RWXU)?;
    open_directory(parent, name)
}

pub(super) fn tree_state(directory: &File) -> io::Result<[u8; 32]> {
    tree_state_with_cancellation(directory, None)
}

fn tree_state_with_cancellation(
    directory: &File,
    cancelled: Option<&dyn Fn() -> bool>,
) -> io::Result<[u8; 32]> {
    check_copy_cancelled(cancelled)?;
    let root = fstat(directory)?;
    if FileType::from_raw_mode(root.st_mode) != FileType::Directory {
        return Err(io::Error::other("copied folder is no longer a directory"));
    }
    inspect(
        directory,
        None,
        &FileState::metadata(&root),
        &mut Vec::new(),
        cancelled,
    )
}

fn inspect(
    directory: &File,
    output: Option<&File>,
    before: &FileState,
    ancestors: &mut Vec<Identity>,
    cancelled: Option<&dyn Fn() -> bool>,
) -> io::Result<[u8; 32]> {
    check_copy_cancelled(cancelled)?;
    // Each level holds descriptors to keep traversal inside the opened folders.
    if ancestors.len() >= 128 {
        return Err(io::Error::other("folder tree is too deep to copy safely"));
    }
    if ancestors.contains(&before.identity) {
        return Err(io::Error::other("source folder tree contains a cycle"));
    }
    ancestors.push(before.identity.clone());
    let mut names = Vec::new();
    for entry in Dir::read_from(directory)? {
        check_copy_cancelled(cancelled)?;
        let entry = entry?;
        let name = entry.file_name();
        if !matches!(name.to_bytes(), b"." | b"..") {
            names.push(name.to_owned());
        }
    }
    names.sort_unstable();
    let mut digest = Sha256::new();
    for name in names {
        check_copy_cancelled(cancelled)?;
        let stat = statat(directory, &name, AtFlags::SYMLINK_NOFOLLOW)?;
        let state = FileState::metadata(&stat);
        if state.identity.device != before.identity.device {
            return Err(io::Error::other(
                "folder contains an item on another volume",
            ));
        }

        digest.update((name.to_bytes().len() as u64).to_le_bytes());
        digest.update(name.to_bytes());
        serde_json::to_writer(&mut digest, &state)?;
        match FileType::from_raw_mode(stat.st_mode) {
            FileType::Directory => {
                let child = open_directory(directory, &name)?;
                if FileState::metadata(&fstat(&child)?) != state {
                    return Err(changed());
                }
                let copy = output
                    .map(|output| make_directory(output, &name))
                    .transpose()?;
                digest.update(inspect(
                    &child,
                    copy.as_ref(),
                    &state,
                    ancestors,
                    cancelled,
                )?);
            }
            FileType::RegularFile => {
                if let Some(output) = output {
                    copy_file(directory, output, &name, &state, cancelled)?;
                }
            }
            FileType::Symlink => {
                let target = readlinkat(directory, &name, Vec::new())?;
                digest.update((target.to_bytes().len() as u64).to_le_bytes());
                digest.update(target.to_bytes());
                if let Some(output) = output {
                    symlinkat(&target, output, &name)?;
                }
            }
            _ => {
                return Err(io::Error::other(format!(
                    "folder contains an unsupported item: {}",
                    name.to_string_lossy()
                )))
            }
        }
        let after = FileState::metadata(&statat(directory, &name, AtFlags::SYMLINK_NOFOLLOW)?);
        if after != state {
            return Err(changed());
        }
    }
    if &FileState::metadata(&fstat(directory)?) != before {
        return Err(changed());
    }
    if let Some(output) = output {
        fchmod(
            output,
            Mode::from_raw_mode(((before.mode & 0o777) | 0o700) as _),
        )?;
        output.sync_all()?;
    }
    ancestors.pop();
    Ok(digest.finalize().into())
}

fn copy_file(
    parent: &File,
    output: &File,
    name: &CStr,
    before: &FileState,
    cancelled: Option<&dyn Fn() -> bool>,
) -> io::Result<()> {
    let input = File::from(openat(
        parent,
        name,
        OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC,
        Mode::empty(),
    )?);
    if FileState::of(&fstat(&input)?)? != *before {
        return Err(changed());
    }
    let staged = File::from(openat(
        output,
        name,
        OFlags::WRONLY | OFlags::CREATE | OFlags::EXCL | OFlags::NOFOLLOW | OFlags::CLOEXEC,
        Mode::RUSR | Mode::WUSR,
    )?);
    stage_file_data_with_cancellation(&input, &staged, cancelled)?;
    finish_staged_file(&staged, before.mode)?;
    if FileState::of(&fstat(&input)?)? != *before {
        return Err(changed());
    }
    Ok(())
}

fn changed() -> io::Error {
    io::Error::other("folder contents changed during traversal")
}
