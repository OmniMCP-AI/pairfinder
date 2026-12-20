use std::ffi::OsString;
use std::io;
use std::os::unix::ffi::OsStringExt;
use std::path::{Path, PathBuf};

pub(super) fn reject_mounts_in(folder: &Path) -> io::Result<()> {
    let mounts = mount_paths()?;
    if mounts.is_empty() || mounts.iter().any(|mount| !mount.is_absolute()) {
        return Err(io::Error::other("can’t verify the mounted volumes"));
    }
    if mounts.iter().any(|mount| mount.starts_with(folder)) {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "Recovery can’t move a folder containing a mounted volume",
        ));
    }
    Ok(())
}

#[cfg(target_os = "macos")]
fn mount_paths() -> io::Result<Vec<PathBuf>> {
    use std::mem::{size_of, MaybeUninit};
    use std::ptr;

    let count = unsafe { libc::getfsstat(ptr::null_mut(), 0, libc::MNT_NOWAIT) };
    if count < 0 {
        return Err(io::Error::last_os_error());
    }
    let capacity = count as usize + 16;
    let bytes = i32::try_from(capacity.saturating_mul(size_of::<libc::statfs>()))
        .map_err(|_| io::Error::other("mount table is too large"))?;
    let mut mounts = Vec::with_capacity(capacity);
    mounts.resize_with(capacity, MaybeUninit::<libc::statfs>::uninit);
    let count = unsafe { libc::getfsstat(mounts.as_mut_ptr().cast(), bytes, libc::MNT_NOWAIT) };
    if count < 0 {
        return Err(io::Error::last_os_error());
    }
    if count as usize >= capacity {
        return Err(io::Error::other("mount table changed; retry the operation"));
    }
    mounts
        .into_iter()
        .take(count as usize)
        .map(|mount| {
            let mount = unsafe { mount.assume_init() };
            let name = mount.f_mntonname;
            let end = name
                .iter()
                .position(|byte| *byte == 0)
                .ok_or_else(|| io::Error::other("mount path is incomplete"))?;
            Ok(PathBuf::from(OsString::from_vec(
                name[..end].iter().map(|byte| *byte as u8).collect(),
            )))
        })
        .collect()
}

#[cfg(target_os = "linux")]
fn mount_paths() -> io::Result<Vec<PathBuf>> {
    use std::io::{BufRead, BufReader};
    let table = std::fs::File::open("/proc/self/mountinfo")?;
    BufReader::new(table)
        .split(b'\n')
        .map(|line| {
            let line = line?;
            let encoded = line
                .split(|byte| *byte == b' ')
                .nth(4)
                .ok_or_else(|| io::Error::other("mount table entry is incomplete"))?;
            let mut bytes = Vec::with_capacity(encoded.len());
            let mut remaining = encoded;
            while let Some((&first, rest)) = remaining.split_first() {
                if first != b'\\' {
                    bytes.push(first);
                    remaining = rest;
                    continue;
                }
                let [a @ b'0'..=b'3', b @ b'0'..=b'7', c @ b'0'..=b'7', tail @ ..] = rest else {
                    return Err(io::Error::other("mount table path has an invalid escape"));
                };
                bytes.push((a - b'0') * 64 + (b - b'0') * 8 + (c - b'0'));
                remaining = tail;
            }
            Ok(PathBuf::from(OsString::from_vec(bytes)))
        })
        .collect()
}
