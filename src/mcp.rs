//! Experimental, opt-in MCP access. See docs/mcp-experimental.md for limitations.
#[cfg(unix)]
pub use crate::mcp_server::{Server, ToolListConnection};
#[cfg(unix)]
#[path = "mcp_disk.rs"]
mod disk;
#[cfg(unix)]
#[path = "mcp_skill_export.rs"]
mod skill_export;
#[cfg(any(target_os = "macos", target_os = "linux"))]
#[path = "mcp_spring_cleaning.rs"]
mod spring_cleaning_moves;
use cap_std::{ambient_authority, fs::Dir};
#[cfg(any(target_os = "macos", target_os = "linux"))]
pub use spring_cleaning_moves::SpringCleaningMove;
#[cfg(any(target_os = "macos", target_os = "linux"))]
pub(crate) use spring_cleaning_moves::SpringCleaningMoveAccess;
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
    #[cfg(unix)]
    revoked: tokio::sync::Notify,
    #[cfg(unix)]
    allow_duplicates: bool,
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
    fn open(root: &Path, _allow_duplicates: bool) -> io::Result<Self> {
        let requested = absolute(root)?;
        let root = fs::canonicalize(&requested)?;
        let dir = Dir::open_ambient_dir(&root, ambient_authority())?;
        let grant = Self {
            dir,
            root,
            requested,
            active: AtomicBool::new(true),
            #[cfg(unix)]
            revoked: tokio::sync::Notify::new(),
            #[cfg(unix)]
            allow_duplicates: _allow_duplicates,
        };
        check(&grant, &|| false)?;
        Ok(grant)
    }

    fn revoke(&self) {
        self.active.store(false, Ordering::Release);
        #[cfg(unix)]
        self.revoked.notify_waiters();
    }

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

fn check(grant: &Grant, cancelled: &dyn Fn() -> bool) -> io::Result<()> {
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
            grant.revoke();
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "granted root changed",
            ));
        }
    }
    grant.check_active()
}

pub(crate) struct AuthorizedRead {
    grant: Arc<Grant>,
    relative: PathBuf,
    #[cfg(unix)]
    scan_directories: disk::ScanDirectories,
}

/// One client session may run an approved Spring Cleaning v1 review on this folder.
#[cfg(unix)]
#[derive(Clone)]
pub struct SpringCleaningV1Grant {
    scope: Arc<Grant>,
    portable: Option<skill_export::SpringCleaningExportV1>,
}

#[cfg(unix)]
impl SpringCleaningV1Grant {
    /// Approve the built-in recipe, which groups drafts together.
    pub fn approve(root: impl AsRef<Path>) -> io::Result<Self> {
        let scope = Grant::open(root.as_ref(), false)?;
        crate::spring_cleaning::check_local_root(&scope.dir)?;
        Ok(Self {
            scope: Arc::new(scope),
            portable: None,
        })
    }

    /// Approve the exact v1 export matching the name and grouping reviewed by the user.
    /// The grant retains that configuration for the lifetime of the connection.
    pub fn approve_export(
        root: impl AsRef<Path>,
        document: impl AsRef<Path>,
        name: &str,
        grouping: &str,
    ) -> io::Result<Self> {
        let portable =
            skill_export::SpringCleaningExportV1::verify(document.as_ref(), name, grouping)?;
        let mut grant = Self::approve(root)?;
        grant.portable = Some(portable);
        Ok(grant)
    }

    pub fn revoke(&self) {
        self.scope.revoke();
    }

    pub(crate) fn is_active(&self) -> bool {
        self.scope.check_active().is_ok()
    }

    pub(crate) fn export_name(&self) -> Option<&str> {
        self.portable.as_ref().map(|export| export.name.as_str())
    }

    pub(crate) fn drafts_with_customers(&self) -> bool {
        self.portable
            .as_ref()
            .is_some_and(|export| export.drafts_with_customers)
    }

    pub(crate) fn authorize(&self) -> io::Result<AuthorizedRead> {
        self.scope.check_active()?;
        Ok(AuthorizedRead::new(self.scope.clone(), PathBuf::new()))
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
    /// Grant metadata access. The legacy content flag is reserved.
    pub fn grant(&self, root: impl AsRef<Path>, _content: bool) -> io::Result<()> {
        self.install_grant(root.as_ref(), false)
    }

    /// Grant metadata and exact duplicate scanning, which reads file data locally.
    #[cfg(unix)]
    pub fn grant_with_duplicates(&self, root: impl AsRef<Path>) -> io::Result<()> {
        self.install_grant(root.as_ref(), true)
    }

    fn install_grant(&self, root: &Path, _allow_duplicates: bool) -> io::Result<()> {
        let grant = Grant::open(root, _allow_duplicates)?;
        let mut roots = self.roots.lock().unwrap();
        let replace = registered_root(&roots, &grant.requested);
        if roots.iter().any(|(key, current)| {
            Some(key) != replace.as_ref()
                && [&grant.root, &grant.requested].into_iter().any(|path| {
                    [&current.root, &current.requested]
                        .into_iter()
                        .any(|occupied| path.starts_with(occupied) || occupied.starts_with(path))
                })
        }) {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "overlapping grants are not supported",
            ));
        }
        if let Some(key) = replace {
            if let Some(previous) = roots.remove(&key) {
                previous.revoke();
            }
        }
        roots.insert(grant.root.clone(), Arc::new(grant));
        Ok(())
    }

    pub fn revoke(&self, root: impl AsRef<Path>) -> io::Result<()> {
        let requested = absolute(root.as_ref())?;
        let mut roots = self.roots.lock().unwrap();
        if let Some(grant) = registered_root(&roots, &requested).and_then(|key| roots.remove(&key))
        {
            grant.revoke();
        }
        Ok(())
    }

    /// Revoke all grants in this registry, including grants held by active requests.
    pub fn revoke_all(&self) {
        for (_, grant) in self.roots.lock().unwrap().drain() {
            grant.revoke();
        }
    }

    #[cfg(unix)]
    pub(crate) fn read_capabilities(&self) -> (bool, bool) {
        let roots = self.roots.lock().unwrap();
        let mut metadata = false;
        for grant in roots.values() {
            if grant.check_active().is_ok() {
                metadata = true;
                if grant.allow_duplicates {
                    return (true, true);
                }
            }
        }
        (metadata, false)
    }

    pub(crate) fn authorize(&self, path: &Path) -> io::Result<AuthorizedRead> {
        let path = absolute(path)?;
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
        grant.check_active()?;
        Ok(AuthorizedRead::new(grant.clone(), relative.to_path_buf()))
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
        self.authorize(path.as_ref())?.list(limit, &cancelled)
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
        self.authorize(path.as_ref())?
            .search(query, limit, &cancelled)
    }

    #[cfg(unix)]
    pub fn preview_metadata(
        &self,
        path: impl AsRef<Path>,
        cancelled: impl Fn() -> bool,
    ) -> io::Result<PreviewMetadata> {
        self.authorize(path.as_ref())?.preview_metadata(&cancelled)
    }

    pub fn preview(&self, _path: impl AsRef<Path>, _limit: usize) -> io::Result<Vec<u8>> {
        Err(io::Error::new(
            io::ErrorKind::Unsupported,
            "content preview is unavailable",
        ))
    }

    pub fn preview_cancellable(
        &self,
        path: impl AsRef<Path>,
        limit: usize,
        _cancelled: &AtomicBool,
    ) -> io::Result<Vec<u8>> {
        self.preview(path, limit)
    }
}

impl AuthorizedRead {
    fn new(grant: Arc<Grant>, relative: PathBuf) -> Self {
        Self {
            grant,
            relative,
            #[cfg(unix)]
            scan_directories: disk::ScanDirectories::default(),
        }
    }

    #[cfg(unix)]
    pub(crate) fn check_active(&self) -> io::Result<()> {
        self.grant.check_active()
    }

    #[cfg(unix)]
    pub(crate) fn revoked(&self) -> impl std::future::Future<Output = ()> + Send + 'static {
        let grant = self.grant.clone();
        async move {
            // Register before checking so revocation between the check and await wakes us.
            let revoked = grant.revoked.notified();
            if grant.active.load(Ordering::Acquire) {
                revoked.await;
            }
        }
    }

    #[cfg(unix)]
    pub(crate) fn revalidate(&self, cancelled: &dyn Fn() -> bool) -> io::Result<()> {
        check(&self.grant, cancelled)?;
        self.scan_directories.revalidate(&self.grant, cancelled)
    }

    pub(crate) fn list(
        &self,
        limit: usize,
        cancelled: &dyn Fn() -> bool,
    ) -> io::Result<ListResult> {
        let grant = &self.grant;
        let relative = &self.relative;
        check(grant, cancelled)?;
        let path = grant.root.join(relative);
        let directory = open_directory(grant, relative)?;
        let identity = directory_identity(&directory)?;
        let mut result = Vec::new();
        let mut truncated = false;
        for entry in directory.entries()? {
            check(grant, cancelled)?;
            let entry = entry?;
            if result.len() == limit.min(1000) {
                truncated = true;
                break;
            }
            result.push(path.join(entry.file_name()));
        }
        check_directory(grant, relative, identity)?;
        check(grant, cancelled)?;
        Ok(ListResult {
            entries: result,
            truncated,
        })
    }

    pub(crate) fn search(
        &self,
        query: &str,
        limit: usize,
        cancelled: &dyn Fn() -> bool,
    ) -> io::Result<SearchResult> {
        let grant = &self.grant;
        let mut pending = vec![(self.relative.clone(), 0usize)];
        let mut sources = Vec::new();
        let mut entries = Vec::new();
        let mut scanned = 0usize;
        let mut truncated = false;
        while let Some((directory, depth)) = pending.pop() {
            check(grant, cancelled)?;
            let dir = open_directory(grant, &directory)?;
            let identity = directory_identity(&dir)?;
            let previous_count = entries.len();
            for entry in dir.entries()? {
                check(grant, cancelled)?;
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
            check_directory(grant, &directory, identity)?;
            if depth == 0 || entries.len() != previous_count {
                sources.push((directory, identity));
            }
            if truncated {
                break;
            }
        }
        for (directory, identity) in sources {
            check(grant, cancelled)?;
            check_directory(grant, &directory, identity)?;
        }
        check(grant, cancelled)?;
        Ok(SearchResult { entries, truncated })
    }

    #[cfg(unix)]
    pub(crate) fn preview_metadata(
        &self,
        cancelled: &dyn Fn() -> bool,
    ) -> io::Result<PreviewMetadata> {
        use rustix::fs::{statat, AtFlags, FileType};

        let relative = &self.relative;
        let grant = &self.grant;
        check(grant, cancelled)?;
        let name = relative.file_name().ok_or_else(path_denied)?;
        let parent_path = relative.parent().unwrap();
        let parent = open_directory(grant, parent_path)?;
        let identity = directory_identity(&parent)?;
        let stat = statat(&parent, name, AtFlags::SYMLINK_NOFOLLOW).map_err(|_| path_denied())?;
        if stat.st_dev != rustix::fs::fstat(&grant.dir)?.st_dev
            || FileType::from_raw_mode(stat.st_mode) != FileType::RegularFile
        {
            return Err(path_denied());
        }
        let size_bytes = u64::try_from(stat.st_size).map_err(|_| path_denied())?;
        check_directory(grant, parent_path, identity)?;
        check(grant, cancelled)?;
        Ok(PreviewMetadata { size_bytes })
    }
}

fn registered_root(roots: &HashMap<PathBuf, Arc<Grant>>, path: &Path) -> Option<PathBuf> {
    roots
        .iter()
        .find(|(root, grant)| root.as_path() == path || grant.requested == path)
        .map(|(root, _)| root.clone())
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
