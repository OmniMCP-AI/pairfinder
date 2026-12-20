use super::*;
use std::os::fd::AsRawFd;

#[derive(Serialize, Deserialize)]
struct SavedRoot {
    path: Vec<u8>,
    identity: Identity,
    born: (i64, i64),
    volume: [u32; 4],
}

/// A saved local relationship. Its evidence allows a fresh review of the two
/// original roots and never serves as approval to apply a copy.
#[derive(Serialize, Deserialize)]
pub struct SavedCopyPair {
    left: SavedRoot,
    right: SavedRoot,
    pub direction: CopyDirection,
}

impl SavedCopyPair {
    pub fn save(left: &Path, right: &Path, direction: CopyDirection) -> io::Result<Self> {
        let left = SavedRoot::save(left)?;
        let right = SavedRoot::save(right)?;
        if left.path().starts_with(right.path())
            || right.path().starts_with(left.path())
            || left.identity == right.identity
        {
            return Err(io::Error::other("saved folders must be separate locations"));
        }
        Ok(Self {
            left,
            right,
            direction,
        })
    }

    pub fn paths(&self) -> (&Path, &Path) {
        (self.left.path(), self.right.path())
    }

    pub(crate) fn open(&self) -> io::Result<(OwnedFd, OwnedFd)> {
        Ok((self.left.open("Left")?, self.right.open("Right")?))
    }

    pub fn check_locations(&self) -> io::Result<()> {
        self.open().map(drop)
    }

    pub fn contains_copy(&self, copy: &ReviewedCopy) -> bool {
        let (source, destination) = match self.direction {
            CopyDirection::LeftToRight => (&self.left, &self.right),
            CopyDirection::RightToLeft => (&self.right, &self.left),
        };
        let matches_root = |saved: &SavedRoot, copy: &DirectoryPath| {
            saved.path == copy.root
                && saved.identity == copy.root_identity
                && saved.identity.device == copy.parent_identity.device
        };
        copy.direction == self.direction
            && matches_root(source, &copy.source)
            && matches_root(destination, &copy.destination)
    }
}

impl SavedRoot {
    fn save(path: &Path) -> io::Result<Self> {
        let fd = open_directory(path)?;
        let reviewed = ReviewRoot::new(path, &fd)?;
        let (stat, volume) = Self::local_identity(&fd)?;
        Ok(Self {
            path: reviewed.canonical.as_os_str().as_bytes().to_vec(),
            identity: reviewed.identity,
            born: (stat.st_birthtime, stat.st_birthtime_nsec),
            volume,
        })
    }

    fn path(&self) -> &Path {
        Path::new(OsStr::from_bytes(&self.path))
    }

    fn open(&self, side: &str) -> io::Result<OwnedFd> {
        (|| {
            let fd = open_directory(self.path())?;
            let (stat, volume) = Self::local_identity(&fd)?;
            let reviewed = ReviewRoot::new(self.path(), &fd)?;
            if reviewed.canonical != self.path()
                || reviewed.identity != self.identity
                || (stat.st_birthtime, stat.st_birthtime_nsec) != self.born
                || volume != self.volume
            {
                return Err(io::Error::other("the original folder changed"));
            }
            Ok(fd)
        })()
        .map_err(|error: io::Error| {
            io::Error::other(format!("{side} saved folder is unavailable: {error}"))
        })
    }

    fn local_identity(fd: &OwnedFd) -> io::Result<(Stat, [u32; 4])> {
        if fs::fstatfs(fd)?.f_flags & libc::MNT_LOCAL as u32 == 0 {
            return Err(io::Error::other("a saved pair requires local folders"));
        }
        fs::accessat(fd, ".", Access::READ_OK | Access::EXEC_OK, AtFlags::EACCESS)?;
        let mut request = libc::attrlist {
            bitmapcount: libc::ATTR_BIT_MAP_COUNT,
            reserved: 0,
            commonattr: 0,
            volattr: libc::ATTR_VOL_UUID | libc::ATTR_VOL_INFO,
            dirattr: 0,
            fileattr: 0,
            forkattr: 0,
        };
        // The returned UUID follows the four-byte response length.
        let mut response = [0_u32; 5];
        let code = unsafe {
            libc::fgetattrlist(
                fd.as_raw_fd(),
                (&mut request as *mut libc::attrlist).cast(),
                response.as_mut_ptr().cast(),
                std::mem::size_of_val(&response),
                0,
            )
        };
        let [length, a, b, c, d] = response;
        let volume = [a, b, c, d];
        if code != 0 || length != 20 || volume == [0; 4] {
            return Err(io::Error::other("the local volume could not be identified"));
        }
        Ok((fs::fstat(fd)?, volume))
    }
}
