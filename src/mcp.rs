//! Work in progress: not an MCP server or a security boundary ready for use.
#[cfg(unix)]
pub use crate::mcp_server::Server;
use cap_std::{ambient_authority, fs::Dir};
use std::{
    collections::HashMap,
    fs,
    io::{self, Read},
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicBool, Ordering},
        Mutex,
    },
};

struct Grant {
    dir: Dir,
    content: bool,
    requested: PathBuf,
}

#[derive(Default)]
pub struct Access {
    roots: Mutex<HashMap<PathBuf, Grant>>,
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

fn authorized_path(path: impl AsRef<Path>) -> io::Result<PathBuf> {
    fs::canonicalize(path).map_err(|_| {
        io::Error::new(
            io::ErrorKind::PermissionDenied,
            "path unavailable or outside granted roots",
        )
    })
}

impl Access {
    pub fn grant(&self, root: impl AsRef<Path>, content: bool) -> io::Result<()> {
        let requested = absolute(root.as_ref())?;
        let root = fs::canonicalize(&requested)?;
        let dir = Dir::open_ambient_dir(&root, ambient_authority())?;
        self.roots.lock().unwrap().insert(
            root,
            Grant {
                dir,
                content,
                requested,
            },
        );
        Ok(())
    }

    pub fn revoke(&self, root: impl AsRef<Path>) -> io::Result<()> {
        let requested = absolute(root.as_ref())?;
        let mut roots = self.roots.lock().unwrap();
        if let Some(key) = roots
            .iter()
            .find(|(_, grant)| grant.requested == requested)
            .map(|(key, _)| key.clone())
        {
            roots.remove(&key);
        } else if let Ok(key) = fs::canonicalize(requested) {
            roots.remove(&key);
        }
        Ok(())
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
        let roots = self.roots.lock().unwrap();
        if cancelled() {
            return Err(io::Error::new(io::ErrorKind::Interrupted, "cancelled"));
        }
        let path = authorized_path(path)?;
        let (root, grant) = roots
            .iter()
            .find(|(root, _)| path.starts_with(root))
            .ok_or_else(|| {
                io::Error::new(
                    io::ErrorKind::PermissionDenied,
                    "path unavailable or outside granted roots",
                )
            })?;
        let relative = path.strip_prefix(root).unwrap();
        let mut result = Vec::new();
        for entry in grant
            .dir
            .open_dir(if relative.as_os_str().is_empty() {
                Path::new(".")
            } else {
                relative
            })?
            .entries()?
        {
            if cancelled() {
                return Err(io::Error::new(io::ErrorKind::Interrupted, "cancelled"));
            }
            let entry = entry?;
            if result.len() == limit.min(1000) {
                return Ok(ListResult {
                    entries: result,
                    truncated: true,
                });
            }
            result.push(path.join(entry.file_name()));
        }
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

    pub(crate) fn search_with(
        &self,
        path: impl AsRef<Path>,
        query: &str,
        limit: usize,
        cancelled: impl Fn() -> bool,
    ) -> io::Result<SearchResult> {
        let roots = self.roots.lock().unwrap();
        let path = authorized_path(path)?;
        let (root, grant) = roots
            .iter()
            .filter(|(root, _)| path.starts_with(root))
            .max_by_key(|(root, _)| root.components().count())
            .ok_or_else(|| {
                io::Error::new(
                    io::ErrorKind::PermissionDenied,
                    "path unavailable or outside granted roots",
                )
            })?;
        let relative = path.strip_prefix(root).unwrap();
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
            if cancelled() {
                return Err(io::Error::new(io::ErrorKind::Interrupted, "cancelled"));
            }
            for entry in grant.dir.open_dir(&directory)?.entries()? {
                if cancelled() {
                    return Err(io::Error::new(io::ErrorKind::Interrupted, "cancelled"));
                }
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
        path: impl AsRef<Path>,
        limit: usize,
        cancelled: impl Fn() -> bool,
    ) -> io::Result<Vec<u8>> {
        let roots = self.roots.lock().unwrap();
        if cancelled() {
            return Err(io::Error::new(io::ErrorKind::Interrupted, "cancelled"));
        }
        let path = authorized_path(path)?;
        let (root, grant) = roots
            .iter()
            .filter(|(root, _)| path.starts_with(root))
            .max_by_key(|(root, _)| root.components().count())
            .ok_or_else(|| {
                io::Error::new(
                    io::ErrorKind::PermissionDenied,
                    "path unavailable or outside granted roots",
                )
            })?;
        if !grant.content {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "content access not granted",
            ));
        }
        let relative = path.strip_prefix(root).unwrap();
        if !grant.dir.metadata(relative)?.is_file() {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "not a regular file",
            ));
        }
        #[cfg(unix)]
        let file = {
            use cap_std::fs::{OpenOptions, OpenOptionsExt};
            let mut options = OpenOptions::new();
            options.read(true).custom_flags(libc::O_NONBLOCK);
            grant.dir.open_with(relative, &options)?
        };
        if !file.metadata()?.is_file() {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "not a regular file",
            ));
        }
        let mut bytes = Vec::new();
        let mut file = file.take(limit.min(65536) as u64);
        let mut chunk = [0u8; 8192];
        loop {
            if cancelled() {
                return Err(io::Error::new(io::ErrorKind::Interrupted, "cancelled"));
            }
            let n = file.read(&mut chunk)?;
            if n == 0 {
                break;
            }
            bytes.extend_from_slice(&chunk[..n]);
        }
        if cancelled() {
            return Err(io::Error::new(io::ErrorKind::Interrupted, "cancelled"));
        }
        Ok(bytes)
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
