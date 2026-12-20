#![cfg(unix)]

use pairfinder_core::free_space::{Monitor, Status};
use std::fs::{self, OpenOptions};
use std::os::fd::AsRawFd;
use std::process::{Child, Command, Stdio};
use std::thread;
use std::time::Duration;

struct OwnedChild(Option<Child>);

impl OwnedChild {
    fn wait(&mut self) -> std::io::Result<std::process::ExitStatus> {
        let result = self.0.as_mut().unwrap().wait();
        if result.is_ok() {
            self.0 = None;
        }
        result
    }
}

impl Drop for OwnedChild {
    fn drop(&mut self) {
        if let Some(child) = &mut self.0 {
            let _ = child.kill();
            let _ = child.wait();
        }
    }
}

#[test]
fn warning_output_reflects_snooze() -> std::io::Result<()> {
    let directory = tempfile::tempdir()?;
    let state = directory.path().join("state.json");
    let run = |arguments: &[&str]| -> std::io::Result<serde_json::Value> {
        let result = Command::new(env!("CARGO_BIN_EXE_pairfinder-space"))
            .arg(&state)
            .args(arguments)
            .arg("--json")
            .output()?;
        assert!(result.status.success(), "{:?}", result.stderr);
        serde_json::from_slice(&result.stdout).map_err(std::io::Error::other)
    };
    assert_eq!(
        run(&["sample", "disk", "100", "1000", "500"])?["warning"],
        true
    );
    assert_eq!(run(&["snooze", "disk", "101", "200"])?["warning"], false);
    assert_eq!(
        run(&["sample", "disk", "201", "1000", "499"])?["warning"],
        true
    );
    Ok(())
}

#[test]
fn preexisting_pid_temporary_file_is_not_removed() {
    let directory = tempfile::tempdir().unwrap();
    let state = directory.path().join("state.json");
    let mut child = OwnedChild(Some(
        Command::new("sh")
            .arg("-c")
            .arg("kill -STOP $$; exec \"$@\"")
            .arg("sh")
            .arg(env!("CARGO_BIN_EXE_pairfinder-space"))
            .arg(&state)
            .args(["sample", "disk", "100", "1000", "500"])
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .unwrap(),
    ));
    let pid = child.0.as_ref().unwrap().id() as libc::pid_t;
    let mut status = 0;
    assert_eq!(
        unsafe { libc::waitpid(pid, &mut status, libc::WUNTRACED) },
        pid
    );
    assert!(libc::WIFSTOPPED(status));
    let collision = state.with_extension(format!("tmp-{pid}"));
    fs::write(&collision, b"preserve me").unwrap();
    assert_eq!(unsafe { libc::kill(pid, libc::SIGCONT) }, 0);
    assert!(child.wait().unwrap().success());
    assert_eq!(fs::read(collision).unwrap(), b"preserve me");
}

#[test]
fn competing_processes_serialize_complete_updates() {
    let directory = tempfile::tempdir().unwrap();
    let state = directory.path().join("state.json");
    let lock = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .open(directory.path().join("state.json.lock"))
        .unwrap();
    assert_eq!(unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_EX) }, 0);
    let spawn = |volume: &str| {
        OwnedChild(Some(
            Command::new(env!("CARGO_BIN_EXE_pairfinder-space"))
                .arg(&state)
                .args(["sample", volume, "100", "1000", "500"])
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .spawn()
                .unwrap(),
        ))
    };
    let mut first = spawn("first");
    let mut second = spawn("second");
    thread::sleep(Duration::from_millis(200));
    assert!(
        first.0.as_mut().unwrap().try_wait().unwrap().is_none(),
        "first process did not wait for the lock"
    );
    assert!(
        second.0.as_mut().unwrap().try_wait().unwrap().is_none(),
        "second process did not wait for the lock"
    );
    assert_eq!(unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_UN) }, 0);
    assert!(first.wait().unwrap().success());
    assert!(second.wait().unwrap().success());
    let saved = Monitor::load(fs::File::open(state).unwrap()).unwrap();
    assert_eq!(saved.status("first", 100), Status::Low);
    assert_eq!(saved.status("second", 100), Status::Low);
}
