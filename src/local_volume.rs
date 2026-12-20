use std::io;
use std::os::fd::{AsFd, AsRawFd};

pub(crate) fn uuid(fd: impl AsFd) -> io::Result<[u32; 4]> {
    let mut request = libc::attrlist {
        bitmapcount: libc::ATTR_BIT_MAP_COUNT,
        reserved: 0,
        commonattr: 0,
        volattr: libc::ATTR_VOL_UUID | libc::ATTR_VOL_INFO,
        dirattr: 0,
        fileattr: 0,
        forkattr: 0,
    };
    // The four-byte response length precedes the UUID.
    let mut response = [0_u32; 5];
    let code = unsafe {
        libc::fgetattrlist(
            fd.as_fd().as_raw_fd(),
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
    Ok(volume)
}
