use super::{valid_leaf, Listing, Transfer, TIMELIMIT};
use crate::local_destination::mutable_path;
use openssh_sftp_client::{metadata::MetaData, Error, Sftp};
use rustix::fs::{fstat, linkat, open, openat, statat, unlinkat, AtFlags, Mode, OFlags};
use rustix::io::Errno;
use std::ffi::{OsStr, OsString};
use std::fs::File;
use std::future::Future;
use std::io::{self, SeekFrom, Write};
use std::os::fd::OwnedFd;
use std::os::unix::{ffi::OsStrExt, fs::PermissionsExt};
use std::path::Path;
use tokio::{io::AsyncSeekExt, time::timeout};

const SOURCE_CHANGED: &str = "The SSH file changed or is no longer a regular file.";
const LOCAL_UNAVAILABLE: &str = "Can’t write to the selected local folder.";
const DIRECTORY_FLAGS: OFlags = OFlags::RDONLY
    .union(OFlags::DIRECTORY)
    .union(OFlags::NOFOLLOW)
    .union(OFlags::CLOEXEC);
const PAYLOAD: &str = "payload";

struct LocalStage<'a> {
    parent: &'a OwnedFd,
    directory: File,
    name: OsString,
}

impl<'a> LocalStage<'a> {
    fn create(folder: &Path, parent: &'a OwnedFd) -> io::Result<Self> {
        let stage = tempfile::Builder::new()
            .prefix(".pairfinder-download-")
            .permissions(std::fs::Permissions::from_mode(0o700))
            .tempdir_in(folder)?;
        let name = stage
            .path()
            .file_name()
            .ok_or_else(|| io::Error::other("missing staging directory name"))?
            .to_owned();
        let directory = File::from(openat(parent, &name, DIRECTORY_FLAGS, Mode::empty())?);
        pairfinder_core::recovery::private_directory_metadata(&directory)?;
        let _ = stage.keep();
        Ok(Self {
            parent,
            directory,
            name,
        })
    }
}

impl Drop for LocalStage<'_> {
    fn drop(&mut self) {
        // Directory-relative cleanup works even if the download folder was moved.
        let _ = unlinkat(&self.directory, PAYLOAD, AtFlags::empty());
        if let (Ok(pinned), Ok(current)) = (
            fstat(&self.directory),
            statat(self.parent, &self.name, AtFlags::SYMLINK_NOFOLLOW),
        ) {
            if (pinned.st_dev, pinned.st_ino) == (current.st_dev, current.st_ino) {
                let _ = unlinkat(self.parent, &self.name, AtFlags::REMOVEDIR);
            }
        }
    }
}

pub(super) async fn download(
    sftp: &Sftp,
    listing: &Listing,
    name: &[u8],
    folder: &Path,
    protected: &[&Path],
    start: impl FnOnce() -> io::Result<()>,
) -> Result<Transfer, &'static str> {
    let row = listing
        .entries
        .iter()
        .find(|entry| entry.kind == "file" && entry.name == name && valid_leaf(name))
        .ok_or("Select a regular file from the current SSH directory.")?;
    let name = OsStr::from_bytes(name);
    let source = Path::new(OsStr::from_bytes(&listing.path)).join(name);
    let requested = folder.join(name);
    if !folder.is_absolute() {
        return Err(LOCAL_UNAVAILABLE);
    }
    let destination = mutable_path(&requested)
        .map_err(|_| "The local destination is unavailable or protected.")?;
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    for root in protected {
        use pairfinder_core::operation_journal::protect_journal_path;
        for path in [&requested, &destination] {
            protect_journal_path(root, path).map_err(|_| "The local destination is protected.")?;
        }
    }
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    if !protected.is_empty() {
        return Err("Local destination protection is unavailable.");
    }
    let folder = destination.parent().ok_or(LOCAL_UNAVAILABLE)?;
    let parent = open(folder, DIRECTORY_FLAGS, Mode::empty()).map_err(|_| LOCAL_UNAVAILABLE)?;
    match statat(&parent, name, AtFlags::SYMLINK_NOFOLLOW) {
        Ok(_) => return Ok(Transfer::Skipped),
        Err(Errno::NOENT) => {}
        Err(_) => return Err(LOCAL_UNAVAILABLE),
    }

    let mut remote = sftp.fs();
    let before = request(remote.symlink_metadata(&source)).await?;
    if !before.file_type().is_some_and(|kind| kind.is_file()) || !same_file(row.metadata, before) {
        return Err(SOURCE_CHANGED);
    }
    let expected_bytes = before
        .len()
        .ok_or("The SSH host did not report a file size.")?;
    let mut handle = request(sftp.open(&source)).await?;
    if !same_file(before, request(handle.metadata()).await?)
        || !same_file(before, request(remote.symlink_metadata(&source)).await?)
    {
        return Err(SOURCE_CHANGED);
    }

    let stage = LocalStage::create(folder, &parent).map_err(|_| LOCAL_UNAVAILABLE)?;
    let mut file = File::from(
        openat(
            &stage.directory,
            PAYLOAD,
            OFlags::WRONLY | OFlags::CREATE | OFlags::EXCL | OFlags::NOFOLLOW | OFlags::CLOEXEC,
            Mode::RUSR | Mode::WUSR,
        )
        .map_err(|_| LOCAL_UNAVAILABLE)?,
    );
    start().map_err(|_| "The SSH browser closed.")?;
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
    }
    if received != expected_bytes || !same_file(before, request(handle.metadata()).await?) {
        return Err(SOURCE_CHANGED);
    }
    request(handle.close()).await?;
    file.sync_all().map_err(|_| LOCAL_UNAVAILABLE)?;
    if !same_file(before, request(remote.symlink_metadata(&source)).await?) {
        return Err(SOURCE_CHANGED);
    }

    let pinned = fstat(&parent).map_err(|_| LOCAL_UNAVAILABLE)?;
    let current = open(folder, DIRECTORY_FLAGS, Mode::empty())
        .and_then(|current| fstat(&current))
        .map_err(|_| LOCAL_UNAVAILABLE)?;
    if (pinned.st_dev, pinned.st_ino) != (current.st_dev, current.st_ino) {
        return Err("The local destination folder moved.");
    }

    // An atomic create leaves any competing entry untouched, including a dangling link.
    match linkat(&stage.directory, PAYLOAD, &parent, name, AtFlags::empty()) {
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

fn same_file(before: MetaData, after: MetaData) -> bool {
    // Reading can update the access time. The available v3 attributes contain no inode.
    (
        before.file_type(),
        before.len(),
        before.modified(),
        before.permissions(),
        before.uid(),
        before.gid(),
    ) == (
        after.file_type(),
        after.len(),
        after.modified(),
        after.permissions(),
        after.uid(),
        after.gid(),
    )
}
