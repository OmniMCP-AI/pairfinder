use std::io;
use std::path::{Path, PathBuf};

pub(super) fn mutable_path(path: &Path) -> io::Result<PathBuf> {
    let leaf = path
        .as_os_str()
        .as_encoded_bytes()
        .rsplit(|byte| *byte == b'/')
        .next();
    let name = match leaf {
        Some(b"" | b"." | b"..") | None => None,
        _ => path.file_name(),
    }
    .ok_or_else(|| {
        io::Error::new(
            io::ErrorKind::InvalidInput,
            "expected a file or folder name",
        )
    })?;
    let parent = path
        .parent()
        .filter(|parent| !parent.as_os_str().is_empty())
        .unwrap_or(Path::new("."))
        .canonicalize()?;
    let destination = parent.join(name);
    let protected = [
        "/System",
        "/Library",
        "/bin",
        "/sbin",
        "/usr",
        "/etc",
        "/private/etc",
        "/dev",
        "/proc",
        "/sys",
    ];
    if parent == Path::new("/")
        || protected
            .iter()
            .any(|root| destination.starts_with(root) || path.starts_with(root))
    {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "system location is protected",
        ));
    }
    Ok(destination)
}
