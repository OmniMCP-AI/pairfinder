use super::*;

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
        let volume = crate::local_volume::uuid(fd)?;
        Ok((fs::fstat(fd)?, volume))
    }
}
