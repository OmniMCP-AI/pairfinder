use super::{
    same_remote_file, valid_leaf, Entry, Listing, ProgressReporter, Transfer, TransferProgress,
    TIMELIMIT,
};
use crate::download_stage::{LocalStage, DIRECTORY_FLAGS};
use crate::local_destination::mutable_path;
use openssh_sftp_client::{Error, Sftp};
use rustix::fs::{fstat, open, statat, AtFlags, Mode};
use rustix::io::Errno;
use std::ffi::OsStr;
use std::future::Future;
use std::io::{self, SeekFrom, Write};
use std::os::fd::OwnedFd;
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use tokio::{io::AsyncSeekExt, time::timeout};

const SOURCE_CHANGED: &str = "The SSH file changed or is no longer a regular file.";
const LOCAL_UNAVAILABLE: &str = "Can’t write to the selected local folder.";

pub(super) struct DownloadTarget {
    requested: PathBuf,
    pub(super) destination: PathBuf,
    parent: OwnedFd,
}

impl DownloadTarget {
    pub(super) fn prepare(
        folder: &Path,
        name: &[u8],
        protected: &[&Path],
    ) -> Result<Self, &'static str> {
        if !folder.is_absolute() || !valid_leaf(name) {
            return Err(LOCAL_UNAVAILABLE);
        }
        let requested = folder.join(OsStr::from_bytes(name));
        let destination = mutable_path(&requested)
            .map_err(|_| "The local destination is unavailable or protected.")?;
        #[cfg(any(target_os = "macos", target_os = "linux"))]
        for root in protected {
            use pairfinder_core::operation_journal::protect_journal_path;
            for path in [&requested, &destination] {
                protect_journal_path(root, path)
                    .map_err(|_| "The local destination is protected.")?;
            }
        }
        #[cfg(not(any(target_os = "macos", target_os = "linux")))]
        if !protected.is_empty() {
            return Err("Local destination protection is unavailable.");
        }
        let directory = destination.parent().ok_or(LOCAL_UNAVAILABLE)?;
        let parent =
            open(directory, DIRECTORY_FLAGS, Mode::empty()).map_err(|_| LOCAL_UNAVAILABLE)?;
        Ok(Self {
            requested,
            destination,
            parent,
        })
    }

    fn check_current(&self) -> Result<(), &'static str> {
        let changed = "The local destination folder changed. Choose it again.";
        let destination = mutable_path(&self.requested).map_err(|_| changed)?;
        if destination != self.destination {
            return Err(changed);
        }
        let pinned = fstat(&self.parent).map_err(|_| changed)?;
        let current = open(
            destination.parent().ok_or(changed)?,
            DIRECTORY_FLAGS,
            Mode::empty(),
        )
        .and_then(|current| fstat(&current))
        .map_err(|_| changed)?;
        if (pinned.st_dev, pinned.st_ino) != (current.st_dev, current.st_ino) {
            return Err(changed);
        }
        Ok(())
    }
}

pub(super) fn selected_file<'a>(
    listing: &'a Listing,
    name: &[u8],
) -> Result<&'a Entry, &'static str> {
    listing
        .entries
        .iter()
        .find(|entry| entry.kind == "file" && entry.name == name && valid_leaf(name))
        .ok_or("Select a regular file from the current SSH directory.")
}

#[cfg(test)]
pub(super) async fn download(
    sftp: &Sftp,
    listing: &Listing,
    name: &[u8],
    folder: &Path,
    protected: &[&Path],
    start: impl FnOnce() -> io::Result<()>,
    report: impl Fn(TransferProgress) -> io::Result<()>,
) -> Result<Transfer, &'static str> {
    let target = DownloadTarget::prepare(folder, name, protected)?;
    download_into(sftp, listing, name, target, start, report).await
}

pub(super) async fn download_into(
    sftp: &Sftp,
    listing: &Listing,
    name: &[u8],
    target: DownloadTarget,
    start: impl FnOnce() -> io::Result<()>,
    report: impl Fn(TransferProgress) -> io::Result<()>,
) -> Result<Transfer, &'static str> {
    let row = selected_file(listing, name)?;
    let name = OsStr::from_bytes(name);
    let source = Path::new(OsStr::from_bytes(&listing.path)).join(name);
    target.check_current()?;
    let folder = target.destination.parent().ok_or(LOCAL_UNAVAILABLE)?;
    match statat(&target.parent, name, AtFlags::SYMLINK_NOFOLLOW) {
        Ok(_) => return Ok(Transfer::Skipped),
        Err(Errno::NOENT) => {}
        Err(_) => return Err(LOCAL_UNAVAILABLE),
    }

    let mut remote = sftp.fs();
    let before = request(remote.symlink_metadata(&source)).await?;
    if !before.file_type().is_some_and(|kind| kind.is_file())
        || !same_remote_file(row.metadata, before)
    {
        return Err(SOURCE_CHANGED);
    }
    let expected_bytes = before
        .len()
        .ok_or("The SSH host did not report a file size.")?;
    let mut handle = request(sftp.open(&source)).await?;
    if !same_remote_file(before, request(handle.metadata()).await?)
        || !same_remote_file(before, request(remote.symlink_metadata(&source)).await?)
    {
        return Err(SOURCE_CHANGED);
    }

    target.check_current()?;
    let stage = LocalStage::create(folder, &target.parent, ".pairfinder-download-")
        .map_err(|_| LOCAL_UNAVAILABLE)?;
    let mut file = stage.create_file().map_err(|_| LOCAL_UNAVAILABLE)?;
    start().map_err(|_| "The SSH browser closed.")?;
    let mut progress = ProgressReporter::new(expected_bytes, report);
    let mut received = 0_u64;
    loop {
        // The SFTP File API advances by the requested count even on a short read.
        // Set the next offset to the number of bytes actually copied.
        handle
            .seek(SeekFrom::Start(received))
            .await
            .map_err(|_| SOURCE_CHANGED)?;
        let Some(data) = request(handle.read(32 * 1024, Default::default())).await? else {
            break;
        };
        received = received
            .checked_add(data.len() as u64)
            .ok_or(SOURCE_CHANGED)?;
        if data.is_empty() || received > expected_bytes {
            return Err(SOURCE_CHANGED);
        }
        file.write_all(&data).map_err(|_| LOCAL_UNAVAILABLE)?;
        progress.copied(received)?;
    }
    if received != expected_bytes {
        return Err(SOURCE_CHANGED);
    }
    progress.finished_copy()?;
    if !same_remote_file(before, request(handle.metadata()).await?) {
        return Err(SOURCE_CHANGED);
    }
    request(handle.close()).await?;
    file.sync_all().map_err(|_| LOCAL_UNAVAILABLE)?;
    if !same_remote_file(before, request(remote.symlink_metadata(&source)).await?) {
        return Err(SOURCE_CHANGED);
    }

    target.check_current()?;

    // An atomic create leaves any competing entry untouched, including a dangling link.
    match stage.publish(name) {
        Ok(()) => Ok(Transfer::Downloaded),
        Err(Errno::EXIST) => Ok(Transfer::Skipped),
        Err(_) => Err("Can’t publish the download without replacing an existing file."),
    }
}

async fn request<T>(operation: impl Future<Output = Result<T, Error>>) -> Result<T, &'static str> {
    timeout(TIMELIMIT, operation)
        .await
        .map_err(|_| "The SSH download timed out.")?
        .map_err(|error| match error {
            Error::SftpError(openssh_sftp_client::error::SftpErrorKind::PermDenied, _) => {
                "Permission denied reading the SSH file."
            }
            Error::SftpError(openssh_sftp_client::error::SftpErrorKind::NoSuchFile, _) => {
                SOURCE_CHANGED
            }
            _ => "The SSH download was interrupted.",
        })
}
