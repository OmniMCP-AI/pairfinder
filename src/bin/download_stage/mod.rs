use rustix::fs::{fstat, linkat, openat, statat, unlinkat, AtFlags, Mode, OFlags};
use std::ffi::{OsStr, OsString};
use std::fs::File;
use std::io;
use std::os::fd::OwnedFd;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;

pub(super) const DIRECTORY_FLAGS: OFlags = OFlags::RDONLY
    .union(OFlags::DIRECTORY)
    .union(OFlags::NOFOLLOW)
    .union(OFlags::CLOEXEC);
const PAYLOAD: &str = "payload";

pub(super) struct LocalStage<'a> {
    parent: &'a OwnedFd,
    directory: File,
    name: OsString,
}

impl<'a> LocalStage<'a> {
    pub(super) fn create(folder: &Path, parent: &'a OwnedFd, prefix: &str) -> io::Result<Self> {
        let stage = tempfile::Builder::new()
            .prefix(prefix)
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

    pub(super) fn create_file(&self) -> io::Result<File> {
        Ok(File::from(openat(
            &self.directory,
            PAYLOAD,
            OFlags::WRONLY | OFlags::CREATE | OFlags::EXCL | OFlags::NOFOLLOW | OFlags::CLOEXEC,
            Mode::RUSR | Mode::WUSR,
        )?))
    }

    pub(super) fn publish(&self, name: &OsStr) -> rustix::io::Result<()> {
        linkat(
            &self.directory,
            PAYLOAD,
            self.parent,
            name,
            AtFlags::empty(),
        )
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
