use rustix::fs::{fstat, linkat, mkdirat, openat, statat, unlinkat, AtFlags, Mode, OFlags, Stat};
use std::ffi::{OsStr, OsString};
use std::fs::File;
use std::io;
use std::os::fd::OwnedFd;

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
    pub(super) fn create(parent: &'a OwnedFd, prefix: &str) -> io::Result<Self> {
        let mut random = [0; 16];
        getrandom::fill(&mut random).map_err(io::Error::other)?;
        let name = OsString::from(format!("{prefix}{:032x}", u128::from_ne_bytes(random)));
        mkdirat(parent, &name, Mode::RWXU)?;
        let created = statat(parent, &name, AtFlags::SYMLINK_NOFOLLOW)?;
        let opened = (|| {
            let directory = File::from(openat(parent, &name, DIRECTORY_FLAGS, Mode::empty())?);
            if !same_directory(&created, &fstat(&directory)?) {
                return Err(io::Error::other(
                    "staging directory changed while opening it",
                ));
            }
            pairfinder_core::recovery::private_directory_metadata(&directory)?;
            Ok(directory)
        })();
        match opened {
            Ok(directory) => Ok(Self {
                parent,
                directory,
                name,
            }),
            Err(error) => {
                remove_stage(parent, &name, &created);
                Err(error)
            }
        }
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
        if let Ok(pinned) = fstat(&self.directory) {
            remove_stage(self.parent, &self.name, &pinned);
        }
    }
}

fn same_directory(first: &Stat, second: &Stat) -> bool {
    (first.st_dev, first.st_ino) == (second.st_dev, second.st_ino)
}

fn remove_stage(parent: &OwnedFd, name: &OsStr, expected: &Stat) {
    if statat(parent, name, AtFlags::SYMLINK_NOFOLLOW)
        .is_ok_and(|current| same_directory(expected, &current))
    {
        let _ = unlinkat(parent, name, AtFlags::REMOVEDIR);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use rustix::fs::open;
    use std::fs;
    use std::io::Write;
    use std::os::unix::fs::PermissionsExt;

    #[test]
    fn stages_in_the_open_folder_and_never_touches_its_replacement() {
        let fixture = tempfile::tempdir().unwrap();
        let chosen = fixture.path().join("chosen");
        let moved = fixture.path().join("moved");
        fs::create_dir(&chosen).unwrap();
        let parent = open(&chosen, DIRECTORY_FLAGS, Mode::empty()).unwrap();
        fs::rename(&chosen, &moved).unwrap();
        fs::create_dir(&chosen).unwrap();
        fs::write(moved.join("existing"), b"keep me").unwrap();

        let stage = LocalStage::create(&parent, ".pairfinder-test-").unwrap();
        let mut payload = stage.create_file().unwrap();
        payload.write_all(b"download").unwrap();
        assert_eq!(payload.metadata().unwrap().permissions().mode() & 0o077, 0);
        let private = fs::read_dir(&moved)
            .unwrap()
            .map(|entry| entry.unwrap())
            .find(|entry| entry.file_type().unwrap().is_dir())
            .unwrap();
        assert_eq!(private.metadata().unwrap().permissions().mode() & 0o077, 0);
        assert_eq!(fs::read_dir(&moved).unwrap().count(), 2);
        assert_eq!(fs::read_dir(&chosen).unwrap().count(), 0);
        assert_eq!(
            stage.publish(OsStr::new("existing")),
            Err(rustix::io::Errno::EXIST)
        );
        stage.publish(OsStr::new("published")).unwrap();
        drop(stage);

        assert_eq!(fs::read(moved.join("existing")).unwrap(), b"keep me");
        assert_eq!(fs::read(moved.join("published")).unwrap(), b"download");
        assert_eq!(fs::read_dir(&moved).unwrap().count(), 2);
        assert_eq!(fs::read_dir(&chosen).unwrap().count(), 0);
    }
}
