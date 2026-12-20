use crate::check_copy_cancelled;
use std::ffi::{c_char, c_int, c_void};
use std::fs::File;
use std::io;
use std::os::fd::AsRawFd;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::ptr;

struct CopyState(libc::copyfile_state_t);

impl Drop for CopyState {
    fn drop(&mut self) {
        unsafe { libc::copyfile_state_free(self.0) };
    }
}

struct Callback<'a> {
    cancelled: &'a dyn Fn() -> bool,
    error: Option<io::Error>,
}

extern "C" fn checkpoint(
    _: c_int,
    stage: c_int,
    _: libc::copyfile_state_t,
    _: *const c_char,
    _: *const c_char,
    context: *mut c_void,
) -> c_int {
    // fcopyfile invokes the callback synchronously while this context is alive.
    let callback = unsafe { &mut *context.cast::<Callback<'_>>() };
    if callback.error.is_some() {
        return libc::COPYFILE_QUIT;
    }
    callback.error = if stage == libc::COPYFILE_ERR {
        Some(io::Error::last_os_error())
    } else {
        // Prevent a caller's cancellation check from unwinding across the C callback.
        match catch_unwind(AssertUnwindSafe(|| {
            check_copy_cancelled(Some(callback.cancelled))
        })) {
            Ok(result) => result.err(),
            Err(_) => Some(io::Error::other("copy cancellation check failed")),
        }
    };
    if callback.error.is_some() {
        libc::COPYFILE_QUIT
    } else {
        libc::COPYFILE_CONTINUE
    }
}

pub(super) fn copy(
    input: &File,
    staged: &File,
    cancelled: Option<&dyn Fn() -> bool>,
) -> io::Result<()> {
    let mut callback = cancelled.map(|cancelled| Callback {
        cancelled,
        error: None,
    });
    let state = if let Some(callback) = &mut callback {
        let state = unsafe { libc::copyfile_state_alloc() };
        if state.is_null() {
            return Err(io::Error::last_os_error());
        }
        let state = CopyState(state);
        let context = ptr::from_mut(callback).cast();
        let result = unsafe {
            libc::copyfile_state_set(state.0, libc::COPYFILE_STATE_STATUS_CTX as u32, context)
        };
        if result < 0 {
            return Err(io::Error::last_os_error());
        }
        let result = unsafe {
            libc::copyfile_state_set(
                state.0,
                libc::COPYFILE_STATE_STATUS_CB as u32,
                checkpoint as *const () as *const c_void,
            )
        };
        if result < 0 {
            return Err(io::Error::last_os_error());
        }
        Some(state)
    } else {
        None
    };
    let result = unsafe {
        libc::fcopyfile(
            input.as_raw_fd(),
            staged.as_raw_fd(),
            state.as_ref().map_or(ptr::null_mut(), |state| state.0),
            libc::COPYFILE_DATA | libc::COPYFILE_XATTR,
        )
    };
    if let Some(error) = callback.and_then(|callback| callback.error) {
        return Err(error);
    }
    if result < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}
