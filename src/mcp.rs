//! Work in progress: not an MCP server or a security boundary ready for use.
//! Preview can block if a regular file is replaced with a FIFO before open.
use cap_std::{ambient_authority, fs::Dir};
use std::{
    collections::HashMap,
    fs,
    io::{self, Read},
    path::{Path, PathBuf},
    sync::Mutex,
};

struct Grant {
    dir: Dir,
    content: bool,
}

#[derive(Default)]
pub struct Access {
    roots: Mutex<HashMap<PathBuf, Grant>>,
}

impl Access {
    pub fn grant(&self, root: impl AsRef<Path>, content: bool) -> io::Result<()> {
        let root = fs::canonicalize(root)?;
        let dir = Dir::open_ambient_dir(&root, ambient_authority())?;
        self.roots
            .lock()
            .unwrap()
            .insert(root, Grant { dir, content });
        Ok(())
    }

    pub fn revoke(&self, root: impl AsRef<Path>) -> io::Result<()> {
        let root = fs::canonicalize(root)?;
        self.roots.lock().unwrap().remove(&root);
        Ok(())
    }

    pub fn list(&self, path: impl AsRef<Path>, limit: usize) -> io::Result<Vec<PathBuf>> {
        let roots = self.roots.lock().unwrap();
        let path = fs::canonicalize(path)?;
        let (root, grant) = roots
            .iter()
            .find(|(root, _)| path.starts_with(root))
            .ok_or_else(|| {
                io::Error::new(io::ErrorKind::PermissionDenied, "outside granted roots")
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
            if result.len() == limit.min(1000) {
                break;
            }
            result.push(path.join(entry?.file_name()));
        }
        Ok(result)
    }

    pub fn preview(&self, path: impl AsRef<Path>, limit: usize) -> io::Result<Vec<u8>> {
        let roots = self.roots.lock().unwrap();
        let path = fs::canonicalize(path)?;
        let (root, grant) = roots
            .iter()
            .filter(|(root, _)| path.starts_with(root))
            .max_by_key(|(root, _)| root.components().count())
            .ok_or_else(|| {
                io::Error::new(io::ErrorKind::PermissionDenied, "outside granted roots")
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
        let file = grant.dir.open(relative)?;
        if !file.metadata()?.is_file() {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "not a regular file",
            ));
        }
        let mut bytes = Vec::new();
        file.take(limit.min(65536) as u64).read_to_end(&mut bytes)?;
        Ok(bytes)
    }
}
