use pairfinder_core::free_space::{Monitor, Status};
use serde_json::{json, Value};
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::Path;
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
#[cfg(unix)]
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
        .truncate(false)
        .open(directory.path().join("state.json.lock"))
        .unwrap();
    lock.lock().unwrap();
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
    lock.unlock().unwrap();
    assert!(first.wait().unwrap().success());
    assert!(second.wait().unwrap().success());
    let saved = Monitor::load(fs::File::open(state).unwrap()).unwrap();
    assert_eq!(saved.status("first", 100), Status::Low);
    assert_eq!(saved.status("second", 100), Status::Low);
}

const DAY: u64 = 86_400;
const GB: u64 = 1_000_000_000;

fn batch(state: &Path, now: u64, request: Value) -> Value {
    let mut child = OwnedChild(Some(
        Command::new(env!("CARGO_BIN_EXE_pairfinder-space"))
            .arg(state)
            .args(["batch", &now.to_string()])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap(),
    ));
    let mut input = child.0.as_mut().unwrap().stdin.take().unwrap();
    writeln!(input, "{request}").unwrap();
    drop(input);
    let output = child.0.take().unwrap().wait_with_output().unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    serde_json::from_slice(&output.stdout).unwrap()
}

fn counters(capacity: u64, free: u64) -> Value {
    json!({"capacity": capacity * GB, "free": free * GB})
}

#[test]
fn a_clock_correction_keeps_valid_history_and_applies_batch_controls() {
    let dir = tempfile::tempdir().unwrap();
    let state = dir.path().join("space.json");

    for day in 0..=1 {
        batch(
            &state,
            day * DAY,
            json!({"observations": {
                "startup": counters(100, 30 - 2 * day),
                "external": counters(100, 40 - 2 * day)
            }}),
        );
    }
    for at in [2 * DAY + 60, 3 * DAY] {
        assert!(Command::new(env!("CARGO_BIN_EXE_pairfinder-space"))
            .arg(&state)
            .args([
                "sample",
                "startup",
                &at.to_string(),
                "100000000000",
                "60000000000"
            ])
            .output()
            .unwrap()
            .status
            .success());
    }

    let observations = json!({"startup": counters(100, 26), "external": counters(100, 36)});
    let corrected = batch(
        &state,
        2 * DAY,
        json!({"observations": observations, "action": "reserve", "value": 27 * GB}),
    );
    assert_eq!(corrected["reserve"], 27 * GB);
    assert_eq!(
        corrected["volumes"]["startup"],
        json!({"warning": true, "message": "Free space is below your reserve"})
    );
    assert_eq!(
        corrected["volumes"]["external"]["message"],
        "4.0 GB consumed in 2.0 days; reserve reached in about 4.5 days"
    );

    let reloaded = batch(&state, 2 * DAY, json!({"observations": observations}));
    assert_eq!(reloaded, corrected);

    let forecast = batch(
        &state,
        3 * DAY,
        json!({
            "observations": {"startup": counters(100, 24), "external": counters(100, 34)},
            "action": "reserve", "value": 20 * GB
        }),
    );
    assert_eq!(
        forecast["volumes"]["startup"]["message"],
        "6.0 GB consumed in 3.0 days; reserve reached in about 2.0 days"
    );
}

#[test]
fn a_remounted_volume_starts_fresh_while_other_volumes_keep_their_history() {
    let dir = tempfile::tempdir().unwrap();
    let state = dir.path().join("space.json");
    // Start with state from the existing single-volume command.
    assert!(Command::new(env!("CARGO_BIN_EXE_pairfinder-space"))
        .arg(&state)
        .args(["sample", "startup", "0", "100000000000", "30000000000"])
        .output()
        .unwrap()
        .status
        .success());

    for day in 1..=7 {
        let result = batch(
            &state,
            day * DAY,
            json!({"observations": {
                "startup": counters(100, 30 - 2 * day),
                "external": counters(100, 30 - 2 * day)
            }}),
        );
        if day == 7 {
            assert_eq!(
                result["volumes"]["startup"]["message"],
                "14.0 GB consumed in 7.0 days; reserve reached in about 3.0 days"
            );
            assert_eq!(
                result["volumes"]["external"]["message"],
                "12.0 GB consumed in 6.0 days; reserve reached in about 3.0 days"
            );
        }
    }

    let detached = batch(
        &state,
        7 * DAY + 1,
        json!({"observations": {"startup": counters(100, 16), "external": null}}),
    );
    assert_eq!(
        detached["volumes"]["external"]["message"],
        "No recent reading"
    );
    assert_eq!(detached["volumes"]["startup"]["warning"], true);
    let returned = batch(
        &state,
        7 * DAY + 2,
        json!({"observations": {"startup": counters(100, 16), "external": counters(100, 16)}}),
    );
    assert_eq!(
        returned["volumes"]["external"]["message"],
        "No low-space warning"
    );
    assert_eq!(returned["volumes"]["startup"]["warning"], true);
}

#[test]
fn controls_apply_to_all_volumes_and_survive_relaunch() {
    let dir = tempfile::tempdir().unwrap();
    let state = dir.path().join("space.json");
    let observations = json!({"startup": counters(100, 20), "external": counters(100, 21)});

    let reserved = batch(
        &state,
        DAY,
        json!({
            "observations": observations, "action": "reserve", "value": 22 * GB
        }),
    );
    assert_eq!(reserved["reserve"], 22 * GB);
    assert_eq!(reserved["volumes"]["startup"]["warning"], true);
    assert_eq!(reserved["volumes"]["external"]["warning"], true);

    batch(
        &state,
        DAY,
        json!({
            "observations": observations, "action": "snooze", "value": 2 * DAY
        }),
    );
    let snoozed = batch(&state, DAY + 1, json!({"observations": observations}));
    assert_eq!(snoozed["volumes"]["external"]["message"], "Alerts snoozed");
    let unsnoozed = batch(&state, 2 * DAY, json!({"observations": observations}));
    assert_eq!(unsnoozed["volumes"]["external"]["warning"], true);

    batch(
        &state,
        2 * DAY,
        json!({"observations": observations, "action": "disable"}),
    );
    let disabled = batch(&state, 2 * DAY + 1, json!({"observations": observations}));
    assert_eq!(
        disabled["volumes"]["startup"]["message"],
        "Monitoring disabled"
    );
    assert_eq!(disabled["volumes"]["external"]["warning"], false);
    let enabled = batch(
        &state,
        2 * DAY + 2,
        json!({"observations": observations, "action": "enable"}),
    );
    assert_eq!(enabled["volumes"]["external"]["warning"], true);
    assert_eq!(enabled["reserve"], 22 * GB);

    let cleared = batch(
        &state,
        2 * DAY + 3,
        json!({"observations": observations, "action": "clear"}),
    );
    assert_eq!(
        cleared["volumes"]["startup"]["message"],
        "No recent reading"
    );
    assert_eq!(
        cleared["volumes"]["external"]["message"],
        "No recent reading"
    );
    assert_eq!(cleared["reserve"], 22 * GB);
}

#[test]
fn a_quick_remount_and_opt_out_both_discard_previous_evidence() {
    let dir = tempfile::tempdir().unwrap();
    let state = dir.path().join("space.json");
    for day in 0..=3 {
        let result = batch(
            &state,
            day * DAY,
            json!({"observations": {
                "remounted": counters(100, 30 - 2 * day), "removed": counters(100, 30 - 2 * day)
            }}),
        );
        if day == 3 {
            assert_eq!(result["volumes"]["remounted"]["warning"], true);
            assert_eq!(result["volumes"]["removed"]["warning"], true);
        }
    }
    let remount = batch(
        &state,
        3 * DAY + 1,
        json!({
            "observations": {"remounted": counters(100, 24)}, "reset": ["remounted"]
        }),
    );
    assert_eq!(
        remount["volumes"]["remounted"]["message"],
        "No low-space warning"
    );
    assert!(remount["volumes"].get("removed").is_none());
    let added_again = batch(
        &state,
        3 * DAY + 2,
        json!({"observations": {
            "remounted": counters(100, 24), "removed": counters(100, 24)
        }}),
    );
    assert_eq!(
        added_again["volumes"]["removed"]["message"],
        "No low-space warning"
    );
}

#[test]
fn a_warning_retires_after_space_levels_off_or_recovers_without_touching_files() {
    let dir = tempfile::tempdir().unwrap();
    let state = dir.path().join("space.json");
    let downloads = dir.path().join("Downloads");
    fs::create_dir(&downloads).unwrap();
    let document = downloads.join("keep.txt");
    fs::write(&document, b"keep my contents").unwrap();

    for (day, free) in [30, 28, 26, 24, 22, 22, 22, 25, 9, 9, 9]
        .into_iter()
        .enumerate()
    {
        let result = batch(
            &state,
            day as u64 * DAY,
            json!({"observations": {"startup": counters(100, free)}}),
        );
        let notice = &result["volumes"]["startup"];
        match day {
            4 => assert_eq!(
                notice["message"],
                "8.0 GB consumed in 4.0 days; reserve reached in about 6.0 days"
            ),
            6 | 7 => assert_eq!(notice["warning"], false, "day {day}: {notice}"),
            10 => assert_eq!(notice["message"], "Free space is below your reserve"),
            _ => {}
        }
    }

    assert_eq!(fs::read(document).unwrap(), b"keep my contents");
    assert_eq!(fs::read_dir(&downloads).unwrap().count(), 1);
}
