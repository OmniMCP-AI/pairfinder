#![cfg(unix)]

use pairfinder_core::disk_usage::{scan, EntryKind, Event, ScanStatus};
use std::fs::{self, File};
use std::os::unix::fs::{symlink, PermissionsExt};
use std::sync::atomic::{AtomicBool, Ordering};

#[test]
fn reports_progress_and_counts_a_sparse_hard_link_once_without_following_loops() {
    let root = tempfile::tempdir().unwrap();
    let folder = root.path().join("nested");
    fs::create_dir(&folder).unwrap();
    let sparse = File::create(folder.join("sparse")).unwrap();
    sparse.set_len(1 << 30).unwrap();
    fs::hard_link(folder.join("sparse"), root.path().join("alias")).unwrap();
    symlink(root.path(), folder.join("loop")).unwrap();

    let mut progress = Vec::new();
    let mut children = Vec::new();
    let summary = scan(root.path(), &[], &AtomicBool::new(false), |event| {
        match event {
            Event::Progress(totals) => progress.push(totals),
            Event::Entry { entry, .. } => children.push(entry.clone()),
            Event::Gap(_) => panic!("symlink should not create a gap"),
            Event::Finished(summary) => assert_eq!(summary.status, ScanStatus::Complete),
        }
        Ok(())
    })
    .unwrap();

    assert_eq!(summary.status, ScanStatus::Complete);
    assert_eq!(summary.totals.logical_bytes, 1 << 30);
    assert!(summary.totals.allocated_bytes < summary.totals.logical_bytes);
    assert_eq!(summary.totals.files, 1);
    assert_eq!(summary.totals.entries, 4);
    assert_eq!(progress.first().unwrap().entries, 0);
    assert!(progress.iter().any(|totals| totals.entries > 0));
    assert!(children
        .iter()
        .any(|entry| entry.kind == EntryKind::Directory));
}

#[test]
fn retains_a_partial_subtotal_when_a_directory_is_denied() {
    let root = tempfile::tempdir().unwrap();
    let denied = root.path().join("denied");
    fs::create_dir(&denied).unwrap();
    fs::write(denied.join("hidden"), [0; 11]).unwrap();
    fs::write(root.path().join("visible"), [0; 7]).unwrap();
    fs::set_permissions(&denied, fs::Permissions::from_mode(0o000)).unwrap();
    let cancel = AtomicBool::new(false);
    let mut gaps = Vec::new();
    let summary = scan(root.path(), &[], &cancel, |event| {
        if let Event::Gap(gap) = event {
            gaps.push(gap.path.clone());
        }
        Ok(())
    });
    fs::set_permissions(&denied, fs::Permissions::from_mode(0o700)).unwrap();

    // Root can enumerate a directory despite its mode on Unix.
    if unsafe { libc::geteuid() } == 0 {
        return;
    }
    let summary = summary.unwrap();
    assert_eq!(summary.status, ScanStatus::Partial);
    assert_eq!(summary.totals.logical_bytes, 7);
    let evidence = serde_json::to_value(summary).unwrap();
    assert!(evidence["local_root"].is_null());
    assert!(evidence["subtrees"].is_null());
    assert_eq!(gaps, [b"denied".to_vec()]);
}

#[test]
fn cancels_without_promoting_observed_bytes_to_a_complete_total() {
    let root = tempfile::tempdir().unwrap();
    for index in 0..4 {
        fs::write(root.path().join(index.to_string()), [0; 5]).unwrap();
    }
    let cancel = AtomicBool::new(false);
    let summary = scan(root.path(), &[], &cancel, |event| {
        if let Event::Progress(totals) = event {
            if totals.entries > 0 {
                cancel.store(true, Ordering::Relaxed);
            }
        }
        Ok(())
    })
    .unwrap();
    assert_eq!(summary.status, ScanStatus::Cancelled);
    assert_eq!(summary.totals.logical_bytes, 5);
    assert!(serde_json::to_value(summary).unwrap()["local_root"].is_null());
}

#[test]
fn refuses_a_symlink_at_the_root_or_along_a_drill_path() {
    let root = tempfile::tempdir().unwrap();
    let outside = tempfile::tempdir().unwrap();
    fs::write(outside.path().join("file"), [0; 15]).unwrap();
    let link = root.path().join("shortcut");
    symlink(outside.path(), &link).unwrap();
    let cancel = AtomicBool::new(false);

    let summary = scan(link.join("."), &[], &cancel, |_| Ok(())).unwrap();
    assert_eq!(summary.status, ScanStatus::Partial);
    assert_eq!(summary.totals.entries, 0);
    let summary = scan(root.path(), &["shortcut".into()], &cancel, |_| Ok(())).unwrap();
    assert_eq!(summary.status, ScanStatus::Partial);
    assert_eq!(summary.totals.entries, 0);
}

#[test]
fn adapter_streams_subtotals_and_rescans_a_selected_child() {
    use serde_json::Value;
    use std::process::Command;

    let root = tempfile::tempdir().unwrap();
    let nested = "nested\nfolder";
    fs::create_dir(root.path().join(nested)).unwrap();
    fs::write(root.path().join(nested).join("file"), [0; 13]).unwrap();
    fs::write(root.path().join("sibling"), [0; 29]).unwrap();

    let collect = |drill: &[&str]| {
        let output = Command::new(env!("CARGO_BIN_EXE_pairfinder-disk-usage"))
            .arg(root.path())
            .args(drill)
            .output()
            .unwrap();
        assert!(output.status.success());
        String::from_utf8(output.stdout)
            .unwrap()
            .lines()
            .map(|line| serde_json::from_str::<Value>(line).unwrap())
            .collect::<Vec<_>>()
    };
    let events = collect(&[]);
    assert_eq!(events.first().unwrap()["type"], "progress");
    assert_eq!(events.first().unwrap()["data"]["logical_bytes"], 0);
    assert!(events.iter().any(|event| {
        event["type"] == "entry"
            && event["data"]["entry"]["name"] == serde_json::json!(nested.as_bytes())
            && event["data"]["entry"]["totals"]["logical_bytes"] == 13
    }));
    let finished = events.last().unwrap();
    assert_eq!(finished["type"], "finished");
    assert_eq!(finished["data"]["status"], "complete");
    assert_eq!(finished["data"]["totals"]["logical_bytes"], 42);

    let child = collect(&[nested]);
    assert_eq!(child.last().unwrap()["data"]["totals"]["logical_bytes"], 13);
}

#[cfg(target_os = "macos")]
#[test]
fn adapter_identifies_only_complete_local_root_scans_for_comparison() {
    use serde_json::Value;
    use std::process::Command;

    let fixture = tempfile::tempdir().unwrap();
    let root = fixture.path().join("chosen");
    fs::create_dir(&root).unwrap();
    let collect = |drill: &[&str]| {
        let output = Command::new(env!("CARGO_BIN_EXE_pairfinder-disk-usage"))
            .arg(&root)
            .args(drill)
            .output()
            .unwrap();
        assert!(output.status.success());
        let stdout = String::from_utf8(output.stdout).unwrap();
        let last: Value = serde_json::from_str(stdout.lines().last().unwrap()).unwrap();
        last["data"].clone()
    };

    let first = collect(&[]);
    assert_eq!(first["status"], "complete");
    assert!(first["local_root"].is_object());
    fs::create_dir(root.join("child")).unwrap();
    assert_eq!(collect(&[])["local_root"], first["local_root"]);
    assert!(collect(&["child"])["local_root"].is_null());

    fs::rename(&root, fixture.path().join("original")).unwrap();
    assert_eq!(collect(&[])["status"], "partial");
    assert!(collect(&[])["local_root"].is_null());
    fs::create_dir(&root).unwrap();
    let replacement = collect(&[]);
    assert!(replacement["local_root"].is_object());
    assert_ne!(replacement["local_root"], first["local_root"]);
}

#[cfg(target_os = "macos")]
#[test]
fn adapter_measures_subtrees_with_identity_from_the_same_scan() {
    use serde_json::Value;
    use std::process::Command;

    let root = tempfile::tempdir().unwrap();
    let changed = root.path().join("changed");
    let replaced = root.path().join("replaced");
    let removed = root.path().join("removed");
    let linked = root.path().join("linked");
    for folder in [&changed, &replaced, &removed, &linked] {
        fs::create_dir(folder).unwrap();
    }
    fs::create_dir(changed.join("nested")).unwrap();
    fs::write(changed.join("nested/file"), [1; 13]).unwrap();
    fs::write(removed.join("file"), [1; 29]).unwrap();
    fs::write(linked.join("file"), [1; 7]).unwrap();
    fs::hard_link(linked.join("file"), root.path().join("alias")).unwrap();

    let take_scan = || {
        let output = Command::new(env!("CARGO_BIN_EXE_pairfinder-disk-usage"))
            .arg(root.path())
            .output()
            .unwrap();
        assert!(output.status.success());
        let last: Value = serde_json::from_slice(
            output
                .stdout
                .split(|&byte| byte == b'\n')
                .filter(|row| !row.is_empty())
                .last()
                .unwrap(),
        )
        .unwrap();
        assert_eq!(last["type"], "finished");
        last["data"].clone()
    };
    let find = |scan: &Value, name: &str| {
        let expected = serde_json::json!(name.as_bytes());
        scan["subtrees"]
            .as_array()
            .expect("local subtree data")
            .iter()
            .find(|branch| branch["name"] == expected)
            .cloned()
    };
    let before = take_scan();
    fs::write(changed.join("nested/file"), [1; 41]).unwrap();
    fs::remove_dir_all(removed).unwrap();
    fs::rename(&replaced, root.path().join("moved")).unwrap();
    fs::create_dir(replaced).unwrap();
    let after = take_scan();

    assert_eq!(before["status"], "complete");
    assert!(before["local_root"]["volume"].is_array());
    assert_eq!(before["local_root"], after["local_root"]);
    let old = find(&before, "changed").unwrap();
    let new = find(&after, "changed").unwrap();
    assert!(old["identity"].is_object());
    assert_eq!(old["identity"], new["identity"]);
    assert_eq!(old["logical"], 13);
    assert_eq!(new["logical"], 41);
    assert_ne!(
        find(&before, "replaced").unwrap()["identity"],
        find(&after, "replaced").unwrap()["identity"]
    );
    assert!(find(&before, "removed").is_some());
    assert!(find(&after, "removed").is_none());
    assert_eq!(find(&after, "linked").unwrap()["has_hard_links"], true);
}

#[cfg(target_os = "macos")]
#[test]
fn a_directory_replaced_during_a_scan_has_no_comparison_identity() {
    let fixture = tempfile::tempdir().unwrap();
    let root = fixture.path().join("chosen");
    fs::create_dir(&root).unwrap();
    fs::write(root.join("file"), [0; 13]).unwrap();
    let mut replaced = false;
    let summary = scan(&root, &[], &AtomicBool::new(false), |event| {
        if !replaced && matches!(event, Event::Entry { .. }) {
            fs::rename(&root, fixture.path().join("original"))?;
            fs::create_dir(&root)?;
            replaced = true;
        }
        Ok(())
    })
    .unwrap();
    assert!(replaced);
    assert_eq!(summary.status, ScanStatus::Complete);
    assert_eq!(summary.totals.logical_bytes, 13);
    assert!(serde_json::to_value(summary).unwrap()["local_root"].is_null());
}

#[cfg(target_os = "macos")]
#[test]
fn moving_a_child_during_a_scan_withholds_growth_evidence() {
    let fixture = tempfile::tempdir().unwrap();
    let root = fixture.path().join("chosen");
    let child = root.join("child");
    fs::create_dir_all(&child).unwrap();
    fs::write(child.join("file"), [1; 13]).unwrap();
    let mut moved = false;
    let summary = scan(&root, &[], &AtomicBool::new(false), |event| {
        if !moved && matches!(event, Event::Entry { entry, .. } if entry.complete) {
            fs::rename(&child, fixture.path().join("moved"))?;
            moved = true;
        }
        Ok(())
    })
    .unwrap();
    assert!(moved);
    assert_eq!(summary.status, ScanStatus::Complete);
    assert_eq!(summary.totals.logical_bytes, 13);
    let evidence = serde_json::to_value(summary).unwrap();
    assert!(evidence["local_root"].is_null());
    assert!(evidence["subtrees"].is_null());

    let stable = scan(&root, &[], &AtomicBool::new(false), |_| Ok(())).unwrap();
    assert_eq!(stable.totals.logical_bytes, 0);
    let evidence = serde_json::to_value(stable).unwrap();
    assert!(evidence["local_root"].is_object());
    assert_eq!(evidence["subtrees"], serde_json::json!([]));
}
