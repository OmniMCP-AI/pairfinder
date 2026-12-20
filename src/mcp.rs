//! Experimental read-only MCP access. See docs/mcp-experimental.md for limitations.
#[cfg(unix)]
pub use crate::mcp_server::Server;
use cap_std::{ambient_authority, fs::Dir};
use std::{
    collections::HashMap,
    fs, io,
    path::{Component, Path, PathBuf},
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc, Mutex,
    },
};

struct Grant {
    dir: Dir,
    root: PathBuf,
    requested: PathBuf,
    active: AtomicBool,
}

#[derive(Default)]
pub struct Access {
    roots: Mutex<HashMap<PathBuf, Arc<Grant>>>,
}

#[derive(Debug, serde::Serialize)]
pub struct SearchResult {
    pub entries: Vec<PathBuf>,
    pub truncated: bool,
}

#[derive(Debug, serde::Serialize)]
pub struct ListResult {
    pub entries: Vec<PathBuf>,
    pub truncated: bool,
}

#[cfg(unix)]
#[derive(Debug)]
pub struct PreviewMetadata {
    pub size_bytes: u64,
}

#[cfg(unix)]
pub trait ReadAccess: Send + Sync {
    fn list(
        &self,
        path: &Path,
        limit: usize,
        cancelled: &dyn Fn() -> bool,
    ) -> io::Result<ListResult>;
    fn search(
        &self,
        path: &Path,
        query: &str,
        limit: usize,
        cancelled: &dyn Fn() -> bool,
    ) -> io::Result<SearchResult>;
    fn preview_metadata(
        &self,
        path: &Path,
        cancelled: &dyn Fn() -> bool,
    ) -> io::Result<PreviewMetadata>;
}

#[cfg(unix)]
impl ReadAccess for Access {
    fn list(
        &self,
        path: &Path,
        limit: usize,
        cancelled: &dyn Fn() -> bool,
    ) -> io::Result<ListResult> {
        self.list_with(path, limit, cancelled)
    }
    fn search(
        &self,
        path: &Path,
        query: &str,
        limit: usize,
        cancelled: &dyn Fn() -> bool,
    ) -> io::Result<SearchResult> {
        self.search_with(path, query, limit, cancelled)
    }
    fn preview_metadata(
        &self,
        path: &Path,
        cancelled: &dyn Fn() -> bool,
    ) -> io::Result<PreviewMetadata> {
        self.preview_metadata(path, cancelled)
    }
}

impl Grant {
    fn check_active(&self) -> io::Result<()> {
        if !self.active.load(Ordering::Acquire) {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "grant revoked",
            ));
        }
        Ok(())
    }
}

fn check(grant: &Grant, cancelled: &impl Fn() -> bool) -> io::Result<()> {
    let was_cancelled = cancelled();
    grant.check_active()?;
    if was_cancelled {
        return Err(io::Error::new(io::ErrorKind::Interrupted, "cancelled"));
    }
    #[cfg(unix)]
    {
        use cap_std::fs::MetadataExt as CapMetadataExt;
        use std::os::unix::fs::MetadataExt as StdMetadataExt;
        let unchanged = fs::canonicalize(&grant.requested).is_ok_and(|path| path == grant.root)
            && grant
                .dir
                .dir_metadata()
                .and_then(|opened| {
                    fs::symlink_metadata(&grant.root).map(|current| {
                        current.is_dir()
                            && opened.dev() == current.dev()
                            && opened.ino() == current.ino()
                    })
                })
                .unwrap_or(false);
        if !unchanged {
            grant.active.store(false, Ordering::Release);
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "granted root changed",
            ));
        }
    }
    grant.check_active()
}

#[cfg(unix)]
pub(crate) struct ResponseGrant(Arc<Grant>);

#[cfg(unix)]
impl ResponseGrant {
    pub(crate) fn check_active(&self) -> io::Result<()> {
        self.0.check_active()
    }
}
#[cfg(unix)]
fn open_directory(grant: &Grant, path: &Path) -> io::Result<Dir> {
    use rustix::fs::{fstat, openat, Mode, OFlags};
    let device = fstat(&grant.dir)?.st_dev;
    let mut dir = grant.dir.try_clone()?;
    for name in path.components() {
        let Component::Normal(name) = name else {
            return Err(path_denied());
        };
        let opened = openat(
            &dir,
            name,
            OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
            Mode::empty(),
        )
        .map_err(|_| path_denied())?;
        if fstat(&opened)?.st_dev != device {
            return Err(path_denied());
        }
        dir = Dir::from_std_file(opened.into());
    }
    Ok(dir)
}

#[cfg(not(unix))]
fn open_directory(grant: &Grant, path: &Path) -> io::Result<Dir> {
    if path.as_os_str().is_empty() {
        grant.dir.try_clone()
    } else {
        grant.dir.open_dir(path)
    }
}

#[cfg(unix)]
fn directory_identity(dir: &Dir) -> io::Result<Option<(u64, u64)>> {
    use cap_std::fs::MetadataExt;
    let metadata = dir.dir_metadata()?;
    Ok(Some((metadata.dev(), metadata.ino())))
}

#[cfg(not(unix))]
fn directory_identity(_: &Dir) -> io::Result<Option<(u64, u64)>> {
    Ok(None)
}

fn check_directory(grant: &Grant, relative: &Path, original: Option<(u64, u64)>) -> io::Result<()> {
    let current = open_directory(grant, relative)?;
    if directory_identity(&current)? != original {
        return Err(path_denied());
    }
    Ok(())
}

impl Access {
    pub fn grant(&self, root: impl AsRef<Path>, _content: bool) -> io::Result<()> {
        let requested = absolute(root.as_ref())?;
        let root = fs::canonicalize(&requested)?;
        let dir = Dir::open_ambient_dir(&root, ambient_authority())?;
        let mut roots = self.roots.lock().unwrap();
        if roots.iter().any(|(existing, grant)| {
            grant.requested != requested
                && existing != &root
                && (root.starts_with(existing) || existing.starts_with(&root))
        }) {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "overlapping grants are not supported",
            ));
        }
        if let Some(key) = roots
            .iter()
            .find(|(_, grant)| grant.requested == requested)
            .map(|(key, _)| key.clone())
        {
            if let Some(previous) = roots.remove(&key) {
                previous.active.store(false, Ordering::Release);
            }
        }
        if let Some(previous) = roots.insert(
            root.clone(),
            Arc::new(Grant {
                dir,
                root,
                requested,
                active: AtomicBool::new(true),
            }),
        ) {
            previous.active.store(false, Ordering::Release);
        }
        Ok(())
    }

    pub fn revoke(&self, root: impl AsRef<Path>) -> io::Result<()> {
        let requested = absolute(root.as_ref())?;
        {
            let mut roots = self.roots.lock().unwrap();
            if let Some(key) = roots
                .iter()
                .find(|(_, grant)| grant.requested == requested)
                .map(|(key, _)| key.clone())
            {
                if let Some(grant) = roots.remove(&key) {
                    grant.active.store(false, Ordering::Release);
                }
                return Ok(());
            }
        }
        if let Ok(key) = fs::canonicalize(requested) {
            if let Some(grant) = self.roots.lock().unwrap().remove(&key) {
                grant.active.store(false, Ordering::Release);
            }
        }
        Ok(())
    }

    fn resolve(&self, path: impl AsRef<Path>) -> io::Result<(PathBuf, Arc<Grant>)> {
        let path = absolute(path.as_ref())?;
        let roots = self.roots.lock().unwrap();
        let (relative, grant) = roots
            .values()
            .flat_map(|grant| {
                let path = &path;
                [&grant.root, &grant.requested]
                    .into_iter()
                    .filter_map(move |root| {
                        path.strip_prefix(root)
                            .ok()
                            .map(|relative| (root, relative, grant))
                    })
            })
            .max_by_key(|(root, _, _)| root.components().count())
            .map(|(_, relative, grant)| (relative, grant))
            .ok_or_else(path_denied)?;
        if relative
            .components()
            .any(|component| !matches!(component, Component::Normal(_)))
        {
            return Err(path_denied());
        }
        Ok((relative.to_path_buf(), grant.clone()))
    }

    #[cfg(unix)]
    pub(crate) fn response_grant(&self, path: &Path) -> io::Result<ResponseGrant> {
        let (_, grant) = self.resolve(path)?;
        grant.check_active()?;
        Ok(ResponseGrant(grant))
    }

    pub fn list(&self, path: impl AsRef<Path>, limit: usize) -> io::Result<Vec<PathBuf>> {
        Ok(self.list_with(path, limit, || false)?.entries)
    }

    pub(crate) fn list_with(
        &self,
        path: impl AsRef<Path>,
        limit: usize,
        cancelled: impl Fn() -> bool,
    ) -> io::Result<ListResult> {
        if cancelled() {
            return Err(io::Error::new(io::ErrorKind::Interrupted, "cancelled"));
        }
        let (relative, grant) = self.resolve(path)?;
        check(&grant, &cancelled)?;
        let path = grant.root.join(&relative);
        let directory = open_directory(&grant, &relative)?;
        let identity = directory_identity(&directory)?;
        let mut result = Vec::new();
        let mut truncated = false;
        for entry in directory.entries()? {
            check(&grant, &cancelled)?;
            let entry = entry?;
            if result.len() == limit.min(1000) {
                truncated = true;
                break;
            }
            result.push(path.join(entry.file_name()));
        }
        check_directory(&grant, &relative, identity)?;
        check(&grant, &cancelled)?;
        Ok(ListResult {
            entries: result,
            truncated,
        })
    }

    pub fn search(
        &self,
        path: impl AsRef<Path>,
        query: &str,
        limit: usize,
        cancelled: &AtomicBool,
    ) -> io::Result<SearchResult> {
        self.search_with(path, query, limit, || cancelled.load(Ordering::Relaxed))
    }

    pub fn search_with(
        &self,
        path: impl AsRef<Path>,
        query: &str,
        limit: usize,
        cancelled: impl Fn() -> bool,
    ) -> io::Result<SearchResult> {
        let (relative, grant) = self.resolve(path)?;
        let mut pending = vec![(relative, 0usize)];
        let mut sources = Vec::new();
        let mut entries = Vec::new();
        let mut scanned = 0usize;
        let mut truncated = false;
        while let Some((directory, depth)) = pending.pop() {
            check(&grant, &cancelled)?;
            let dir = open_directory(&grant, &directory)?;
            let identity = directory_identity(&dir)?;
            let previous_count = entries.len();
            for entry in dir.entries()? {
                check(&grant, &cancelled)?;
                if scanned == 10_000 || entries.len() == limit.min(1000) {
                    truncated = true;
                    break;
                }
                scanned += 1;
                let entry = entry?;
                let name = entry.file_name();
                let child = directory.join(&name);
                let kind = entry.file_type()?;
                if kind.is_dir() && depth < 63 {
                    pending.push((child.clone(), depth + 1));
                }
                if kind.is_dir() && depth == 63 {
                    truncated = true;
                    break;
                }
                if name.to_string_lossy().contains(query) {
                    entries.push(grant.root.join(child));
                }
            }
            check_directory(&grant, &directory, identity)?;
            if depth == 0 || entries.len() != previous_count {
                sources.push((directory, identity));
            }
            if truncated {
                break;
            }
        }
        for (directory, identity) in sources {
            check(&grant, &cancelled)?;
            check_directory(&grant, &directory, identity)?;
        }
        check(&grant, &cancelled)?;
        Ok(SearchResult { entries, truncated })
    }

    #[cfg(unix)]
    pub fn preview_metadata(
        &self,
        path: impl AsRef<Path>,
        cancelled: impl Fn() -> bool,
    ) -> io::Result<PreviewMetadata> {
        use rustix::fs::{statat, AtFlags, FileType};

        let (relative, grant) = self.resolve(path)?;
        check(&grant, &cancelled)?;
        let name = relative.file_name().ok_or_else(path_denied)?;
        let parent_path = relative.parent().unwrap();
        let parent = open_directory(&grant, parent_path)?;
        let identity = directory_identity(&parent)?;
        let stat = statat(&parent, name, AtFlags::SYMLINK_NOFOLLOW).map_err(|_| path_denied())?;
        if stat.st_dev != rustix::fs::fstat(&grant.dir)?.st_dev
            || FileType::from_raw_mode(stat.st_mode) != FileType::RegularFile
        {
            return Err(path_denied());
        }
        let size_bytes = u64::try_from(stat.st_size).map_err(|_| path_denied())?;
        check_directory(&grant, parent_path, identity)?;
        check(&grant, &cancelled)?;
        Ok(PreviewMetadata { size_bytes })
    }

    #[cfg(unix)]
    pub fn preview(&self, path: impl AsRef<Path>, limit: usize) -> io::Result<Vec<u8>> {
        self.preview_with(path, limit, || false)
    }

    #[cfg(unix)]
    pub fn preview_cancellable(
        &self,
        path: impl AsRef<Path>,
        limit: usize,
        cancelled: &AtomicBool,
    ) -> io::Result<Vec<u8>> {
        self.preview_with(path, limit, || cancelled.load(Ordering::Relaxed))
    }

    #[cfg(unix)]
    pub(crate) fn preview_with(
        &self,
        _path: impl AsRef<Path>,
        _limit: usize,
        _cancelled: impl Fn() -> bool,
    ) -> io::Result<Vec<u8>> {
        Err(io::Error::new(
            io::ErrorKind::Unsupported,
            "content preview is unavailable",
        ))
    }

    #[cfg(not(unix))]
    pub fn preview(&self, _path: impl AsRef<Path>, _limit: usize) -> io::Result<Vec<u8>> {
        Err(io::Error::new(
            io::ErrorKind::Unsupported,
            "preview is not supported on this platform",
        ))
    }

    #[cfg(not(unix))]
    pub fn preview_cancellable(
        &self,
        _path: impl AsRef<Path>,
        _limit: usize,
        _cancelled: &AtomicBool,
    ) -> io::Result<Vec<u8>> {
        Err(io::Error::new(
            io::ErrorKind::Unsupported,
            "preview is not supported on this platform",
        ))
    }
}

fn path_denied() -> io::Error {
    io::Error::new(
        io::ErrorKind::PermissionDenied,
        "path unavailable or outside granted roots",
    )
}

fn absolute(path: &Path) -> io::Result<PathBuf> {
    if path.as_os_str().is_empty() {
        return Err(path_denied());
    }
    if path.is_absolute() {
        Ok(path.to_path_buf())
    } else {
        Ok(std::env::current_dir()?.join(path))
    }
}
