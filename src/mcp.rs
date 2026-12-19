//! Work in progress: not an MCP server or a security boundary ready for use.
#[cfg(unix)]
pub use crate::mcp_server::Server;
use cap_std::{ambient_authority, fs::Dir};
use std::{
    collections::HashMap,
    fs, io,
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc, Mutex,
    },
};

struct Grant {
    dir: Dir,
    requested: PathBuf,
    active: AtomicBool,
}

#[derive(Default)]
pub struct Access {
    roots: Mutex<HashMap<PathBuf, Arc<Grant>>>,
}

#[derive(Debug)]
pub struct SearchResult {
    pub entries: Vec<PathBuf>,
    pub truncated: bool,
}

#[derive(Debug)]
pub struct ListResult {
    pub entries: Vec<PathBuf>,
    pub truncated: bool,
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
    fn preview(
        &self,
        path: &Path,
        limit: usize,
        cancelled: &dyn Fn() -> bool,
    ) -> io::Result<Vec<u8>>;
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
    fn preview(
        &self,
        path: &Path,
        limit: usize,
        cancelled: &dyn Fn() -> bool,
    ) -> io::Result<Vec<u8>> {
        self.preview_with(path, limit, cancelled)
    }
}

fn authorized_path(path: impl AsRef<Path>) -> io::Result<PathBuf> {
    fs::canonicalize(path).map_err(|_| {
        io::Error::new(
            io::ErrorKind::PermissionDenied,
            "path unavailable or outside granted roots",
        )
    })
}

fn check(grant: &Grant, cancelled: &impl Fn() -> bool) -> io::Result<()> {
    let was_cancelled = cancelled();
    if !grant.active.load(Ordering::Acquire) {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "grant revoked",
        ));
    }
    if was_cancelled {
        return Err(io::Error::new(io::ErrorKind::Interrupted, "cancelled"));
    }
    #[cfg(unix)]
    {
        use cap_std::fs::MetadataExt as CapMetadataExt;
        use std::os::unix::fs::MetadataExt as StdMetadataExt;
        let unchanged = grant
            .dir
            .dir_metadata()
            .and_then(|opened| {
                fs::metadata(&grant.requested)
                    .map(|current| opened.dev() == current.dev() && opened.ino() == current.ino())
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
    Ok(())
}

#[cfg(unix)]
fn open_directory(grant: &Grant, path: &Path) -> io::Result<Dir> {
    use cap_std::fs::{MetadataExt, OpenOptions, OpenOptionsExt};
    use std::path::Component;
    let device = grant.dir.dir_metadata()?.dev();
    let mut dir = grant.dir.try_clone()?;
    for component in path.components() {
        match component {
            Component::CurDir => continue,
            Component::Normal(name) => {
                let mut options = OpenOptions::new();
                options
                    .read(true)
                    .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW);
                let opened = dir.open_with(name, &options)?;
                let metadata = opened.metadata()?;
                if !metadata.is_dir() || metadata.dev() != device {
                    return Err(io::Error::new(
                        io::ErrorKind::PermissionDenied,
                        "directory crosses grant device",
                    ));
                }
                dir = Dir::from_std_file(opened.into_std());
            }
            _ => {
                return Err(io::Error::new(
                    io::ErrorKind::PermissionDenied,
                    "invalid directory path",
                ))
            }
        }
    }
    Ok(dir)
}

#[cfg(not(unix))]
fn open_directory(grant: &Grant, path: &Path) -> io::Result<Dir> {
    grant.dir.open_dir(path)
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
            root,
            Arc::new(Grant {
                dir,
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

    fn resolve(&self, path: impl AsRef<Path>) -> io::Result<(PathBuf, PathBuf, Arc<Grant>)> {
        let path = authorized_path(path)?;
        let roots = self.roots.lock().unwrap();
        let (root, grant) = roots
            .iter()
            .find(|(root, _)| path.starts_with(root))
            .ok_or_else(|| {
                io::Error::new(
                    io::ErrorKind::PermissionDenied,
                    "path unavailable or outside granted roots",
                )
            })?;
        Ok((path.clone(), root.clone(), grant.clone()))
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
        let (path, root, grant) = self.resolve(path)?;
        check(&grant, &cancelled)?;
        let relative = path.strip_prefix(&root).unwrap();
        let mut result = Vec::new();
        for entry in open_directory(
            &grant,
            if relative.as_os_str().is_empty() {
                Path::new(".")
            } else {
                relative
            },
        )?
        .entries()?
        {
            check(&grant, &cancelled)?;
            let entry = entry?;
            if result.len() == limit.min(1000) {
                return Ok(ListResult {
                    entries: result,
                    truncated: true,
                });
            }
            result.push(path.join(entry.file_name()));
        }
        check(&grant, &cancelled)?;
        Ok(ListResult {
            entries: result,
            truncated: false,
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
        let (path, root, grant) = self.resolve(path)?;
        let relative = path.strip_prefix(&root).unwrap();
        let mut pending = vec![(
            if relative.as_os_str().is_empty() {
                PathBuf::from(".")
            } else {
                relative.to_path_buf()
            },
            0usize,
        )];
        let mut entries = Vec::new();
        let mut scanned = 0usize;
        while let Some((directory, depth)) = pending.pop() {
            check(&grant, &cancelled)?;
            for entry in open_directory(&grant, &directory)?.entries()? {
                check(&grant, &cancelled)?;
                if scanned == 10_000 || entries.len() == limit.min(1000) {
                    return Ok(SearchResult {
                        entries,
                        truncated: true,
                    });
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
                    return Ok(SearchResult {
                        entries,
                        truncated: true,
                    });
                }
                if name.to_string_lossy().contains(query) {
                    entries.push(root.join(child));
                }
            }
        }
        check(&grant, &cancelled)?;
        Ok(SearchResult {
            entries,
            truncated: false,
        })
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

fn absolute(path: &Path) -> io::Result<PathBuf> {
    if path.is_absolute() {
        Ok(path.to_path_buf())
    } else {
        Ok(std::env::current_dir()?.join(path))
    }
}
