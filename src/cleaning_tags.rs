// Finder's user tag attribute is an array of strings in a property list, with
// a trailing newline and color index on colored tags. Keep the raw bytes for
// approval and use the decoded records to reverse just the approved addition.
use objc2_core_foundation::{
    CFArray, CFData, CFPropertyListCreateData, CFPropertyListCreateWithData, CFPropertyListFormat,
    CFString, CFType,
};
use std::fs::File;
use std::io;
use std::os::fd::AsRawFd;
use std::ptr;

const ATTRIBUTE: &std::ffi::CStr = c"com.apple.metadata:_kMDItemUserTags";
pub(super) const NAME: &str = "Review";
const ADDITION: &str = "Review\n0";
// Prior bytes are written into the recovery journal for every approved tag.
const MAX_REVIEW_BYTES: usize = 1024;
const MAX_ATTRIBUTE_BYTES: usize = 1024 * 1024;

fn invalid() -> io::Error {
    io::Error::other("Finder tag metadata is unreadable or too large.")
}

fn read(file: &File, limit: usize) -> io::Result<Option<Vec<u8>>> {
    let fd = file.as_raw_fd();
    let size = unsafe { libc::fgetxattr(fd, ATTRIBUTE.as_ptr(), ptr::null_mut(), 0, 0, 0) };
    if size < 0 {
        let error = io::Error::last_os_error();
        return if error.raw_os_error() == Some(libc::ENOATTR) {
            Ok(None)
        } else {
            Err(error)
        };
    }
    if size as usize > limit {
        return Err(invalid());
    }
    let mut bytes = vec![0u8; (size as usize).max(1)];
    let count = unsafe {
        libc::fgetxattr(
            fd,
            ATTRIBUTE.as_ptr(),
            bytes.as_mut_ptr().cast(),
            bytes.len(),
            0,
            0,
        )
    };
    if count < 0 {
        return Err(io::Error::last_os_error());
    }
    if count != size {
        return Err(io::Error::other("Finder tags changed while reading."));
    }
    bytes.truncate(count as usize);
    Ok(Some(bytes))
}

pub(super) fn added(original: Option<&[u8]>) -> io::Result<Option<Vec<u8>>> {
    let mut tags = records(original)?;
    if tags.iter().any(|tag| matches_name(tag)) {
        return Ok(None);
    }
    tags.push(ADDITION.into());
    encode(&tags).map(Some)
}

/// The outer option indicates a change. The inner option is the replacement
/// metadata, or absence when the attribute must be removed.
pub(super) fn remove_added(
    current: &[u8],
    original: Option<&[u8]>,
) -> io::Result<Option<Option<Vec<u8>>>> {
    let mut tags = records(Some(current))?;
    let mut before = records(original)?;
    before.push(ADDITION.into());
    if tags == before {
        return Ok(Some(original.map(<[u8]>::to_vec)));
    }
    let mut matching = tags.iter().enumerate().filter(|(_, tag)| matches_name(tag));
    let Some((index, tag)) = matching.next() else {
        return Ok(None);
    };
    if tag != ADDITION || matching.next().is_some() {
        return Err(io::Error::other(
            "The Review tag was edited again. The later change was kept.",
        ));
    }
    tags.remove(index);
    if tags.is_empty() {
        return Ok(Some(None));
    }
    Ok(Some(Some(encode(&tags)?)))
}

fn display_name(tag: &str) -> &str {
    match tag.rsplit_once('\n') {
        Some((name, color)) if color.parse::<i32>().is_ok() => name,
        _ => tag,
    }
}

fn matches_name(tag: &str) -> bool {
    display_name(tag).eq_ignore_ascii_case(NAME)
}

pub(super) fn replace(file: &File, expected: Option<&[u8]>, next: Option<&[u8]>) -> io::Result<()> {
    // Existing xattrs have no atomic compare-and-swap on macOS.
    if read(file, MAX_ATTRIBUTE_BYTES)?.as_deref() != expected {
        return Err(io::Error::other("Finder tags changed before the update."));
    }
    let fd = file.as_raw_fd();
    let result = match next {
        Some(bytes) => unsafe {
            let flags = if expected.is_none() {
                libc::XATTR_CREATE
            } else {
                libc::XATTR_REPLACE
            };
            libc::fsetxattr(
                fd,
                ATTRIBUTE.as_ptr(),
                bytes.as_ptr().cast(),
                bytes.len(),
                0,
                flags,
            )
        },
        None => unsafe { libc::fremovexattr(fd, ATTRIBUTE.as_ptr(), 0) },
    };
    if result != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

pub(super) fn read_current(file: &File) -> io::Result<Option<Vec<u8>>> {
    read(file, MAX_ATTRIBUTE_BYTES)
}

pub(super) fn review(file: &File) -> io::Result<Option<(Option<Vec<u8>>, Vec<String>)>> {
    let bytes = read(file, MAX_REVIEW_BYTES)?;
    let tags = records(bytes.as_deref())?;
    if tags.iter().any(|tag| matches_name(tag)) {
        return Ok(None);
    }
    let names = tags
        .iter()
        .map(|tag| display_name(tag).to_owned())
        .collect();
    Ok(Some((bytes, names)))
}

fn records(bytes: Option<&[u8]>) -> io::Result<Vec<String>> {
    let Some(bytes) = bytes else {
        return Ok(vec![]);
    };
    // CoreFoundation accepts null optional format and error outputs.
    let plist = unsafe {
        CFPropertyListCreateWithData(
            None,
            Some(&CFData::from_bytes(bytes)),
            0,
            ptr::null_mut(),
            ptr::null_mut(),
        )
    }
    .and_then(|value| value.downcast::<CFArray>().ok())
    .ok_or_else(invalid)?;
    // A property list array contains only CoreFoundation objects.
    let plist = unsafe { plist.cast_unchecked::<CFType>() };
    plist
        .iter()
        .map(|value| {
            let tag = value.downcast::<CFString>().map_err(|_| invalid())?;
            let text = tag.to_string();
            if *tag != *CFString::from_str(&text) {
                return Err(invalid());
            }
            Ok(text)
        })
        .collect()
}

fn encode(tags: &[String]) -> io::Result<Vec<u8>> {
    let strings: Vec<_> = tags.iter().map(|tag| CFString::from_str(tag)).collect();
    let array = CFArray::from_retained_objects(&strings);
    let data = unsafe {
        CFPropertyListCreateData(
            None,
            Some(&array),
            CFPropertyListFormat::BinaryFormat_v1_0,
            0,
            ptr::null_mut(),
        )
    }
    .ok_or_else(invalid)?;
    if data.len() > MAX_ATTRIBUTE_BYTES {
        return Err(invalid());
    }
    Ok(data.to_vec())
}
