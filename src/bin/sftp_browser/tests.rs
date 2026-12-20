use super::*;

#[cfg(target_os = "macos")]
#[tokio::test]
async fn browse_real_directories_with_literal_names() {
    // The macOS OpenSSH subsystem can serve a fixture directly over stdin/stdout.
    let fixture = tempfile::tempdir().unwrap();
    let folder = fixture.path().join("- folder *\nline");
    std::fs::create_dir(&folder).unwrap();
    std::fs::write(folder.join("file.txt"), "fixture").unwrap();
    std::os::unix::fs::symlink(&folder, fixture.path().join("link")).unwrap();
    let mut command = Command::new("/usr/libexec/sftp-server");
    command.arg("-R").current_dir(fixture.path());
    let mut transport = Transport::spawn(command).unwrap();
    let results = timeout(Duration::from_secs(3), async {
        let sftp = transport.connect().await.unwrap();
        let root = list(&sftp, b".").await.unwrap();
        let nested = list(&sftp, folder.as_os_str().as_bytes()).await.unwrap();
        (root, nested)
    })
    .await;
    transport.stop().await;
    let (root, nested) = results.expect("the local SFTP subsystem should respond");
    let directory = root
        .entries
        .iter()
        .find(|entry| entry.kind == "directory")
        .unwrap();
    assert_eq!(directory.name, b"- folder *\nline");
    assert!(root
        .entries
        .iter()
        .any(|entry| entry.name == b"link" && entry.kind == "link"));

    assert_eq!(nested.entries[0].name, b"file.txt");
    assert_eq!(nested.entries[0].kind, "file");
}

#[tokio::test]
async fn cancelling_a_stalled_connection_reaps_the_transport() {
    let fixture = tempfile::tempdir().unwrap();
    let pid_path = fixture.path().join("pid");
    let mut command = Command::new("/bin/sh");
    command
        .args([
            "-c",
            "printf '%s' \"$$\" > \"$1\"; exec /bin/sleep 60",
            "fixture",
        ])
        .arg(&pid_path);
    let (_sender, requests) = mpsc::channel(1);
    let mut pid = None;
    serve(command, requests, async {
        pid = timeout(Duration::from_secs(3), async {
            loop {
                if let Ok(pid) = std::fs::read_to_string(&pid_path) {
                    if let Ok(pid) = pid.parse::<i32>() {
                        break pid;
                    }
                }
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .ok();
    })
    .await
    .unwrap();
    let pid = pid.expect("the local transport should start before cancellation");
    assert_eq!(unsafe { libc::kill(pid, 0) }, -1);
    assert_eq!(io::Error::last_os_error().raw_os_error(), Some(libc::ESRCH));
}

#[tokio::test]
async fn openssh_uses_configured_identity_and_requires_a_known_host() {
    let fixture = tempfile::tempdir().unwrap();
    let config = fixture.path().join("config");
    std::fs::write(
        &config,
        concat!(
            "Host pairfinder-fixture\n",
            "    HostName unused.invalid\n",
            "    User fixture-user\n",
            "    StrictHostKeyChecking no\n",
            "    NoHostAuthenticationForLocalhost yes\n",
            "    VerifyHostKeyDNS yes\n",
            "    UpdateHostKeys yes\n",
            "    ForwardAgent yes\n",
            "    RemoteCommand pwd\n",
        ),
    )
    .unwrap();
    let command = ssh_command("pairfinder-fixture", None).unwrap();
    let output = Command::new(command.as_std().get_program())
        .args(["-G", "-F"])
        .arg(&config)
        .args(command.as_std().get_args())
        .output()
        .await
        .unwrap();
    assert!(output.status.success(), "OpenSSH rejected the arguments");
    let effective = String::from_utf8(output.stdout).unwrap();
    for line in [
        "hostname unused.invalid",
        "user fixture-user",
        "batchmode yes",
        "forwardagent no",
        "clearallforwardings yes",
    ] {
        assert!(
            effective.lines().any(|value| value == line),
            "Missing OpenSSH option {line}"
        );
    }
    assert!(effective.lines().any(|line| matches!(
        line,
        "stricthostkeychecking true" | "stricthostkeychecking yes"
    )));
    for option in [
        "nohostauthenticationforlocalhost",
        "verifyhostkeydns",
        "updatehostkeys",
    ] {
        assert!(
            effective.lines().any(|line| {
                line.split_once(' ')
                    .is_some_and(|(name, value)| name == option && matches!(value, "false" | "no"))
            }),
            "OpenSSH did not disable {option}"
        );
    }
    assert!(!effective.contains("remotecommand pwd"));
    assert!(ssh_command("-oProxyCommand=anything", None).is_err());
    assert!(ssh_command("other@host", None).is_err());
    let command = ssh_command("pairfinder-fixture", Some("reviewed-account")).unwrap();
    let output = Command::new(command.as_std().get_program())
        .args(["-G", "-F"])
        .arg(&config)
        .args(command.as_std().get_args())
        .output()
        .await
        .unwrap();
    assert!(
        output.status.success(),
        "OpenSSH rejected the explicit account"
    );
    assert!(String::from_utf8(output.stdout)
        .unwrap()
        .lines()
        .any(|line| line == "user reviewed-account"));
    assert!(ssh_command("pairfinder-fixture", Some("-invalid")).is_err());
}

#[cfg(target_os = "macos")]
#[tokio::test]
async fn reports_measured_progress_before_publishing_in_both_directions() {
    use serde_json::{json, Value};
    use std::{cell::RefCell, fs};

    let fixture = tempfile::tempdir().unwrap();
    let local = fixture.path().join("local");
    let remote = fixture.path().join("remote");
    fs::create_dir(&local).unwrap();
    fs::create_dir(&remote).unwrap();
    let upload = local.join("upload");
    let download = remote.join("download");
    let upload_bytes = vec![0xA5; 196_613];
    let download_bytes = vec![0xBD; 131_083];
    fs::write(&upload, &upload_bytes).unwrap();
    fs::write(&download, &download_bytes).unwrap();
    let mut command = Command::new("/usr/libexec/sftp-server");
    command.current_dir(&remote);
    let mut transport = Transport::spawn(command).unwrap();
    let pid = transport.group;
    let replies = RefCell::new(Vec::<Value>::new());
    let result = timeout(Duration::from_secs(3), async {
        let sftp = transport.connect().await.unwrap();
        let (tx, rx) = mpsc::channel(3);
        let directory = fs::canonicalize(&remote).unwrap();
        let directory = directory.as_os_str().as_bytes().to_vec();
        for wire_request in [
            json!({"download": {
                "directory": directory,
                "name": b"download",
                "folder": local.as_os_str().as_bytes(),
                "protected": [],
                "progress": true
            }}),
            json!({"prepare_upload": {
                "directory": directory,
                "source": upload.as_os_str().as_bytes()
            }}),
            json!({"upload": true, "progress": true}),
        ] {
            assert!(tx
                .try_send(serde_json::from_value(wire_request).unwrap())
                .is_ok());
        }
        drop(tx);
        browse(&sftp, rx, &mut UploadActivity::default(), |reply| {
            let reply = serde_json::to_value(reply)?;
            let mut replies = replies.borrow_mut();
            if reply.get("transfer_progress").is_some() {
                let destination = if replies
                    .iter()
                    .any(|reply| reply["transfer"] == "downloaded")
                {
                    remote.join("upload")
                } else {
                    local.join("download")
                };
                if destination.exists() {
                    return Err(io::Error::other("destination was already published"));
                }
            }
            replies.push(reply);
            Ok(())
        })
        .await
    })
    .await;
    transport.stop().await;
    assert_eq!(unsafe { libc::kill(pid, 0) }, -1);
    assert_eq!(io::Error::last_os_error().raw_os_error(), Some(libc::ESRCH));
    result
        .expect("the SFTP transfer should finish promptly")
        .unwrap();

    let replies = replies.into_inner();
    let downloaded = replies
        .iter()
        .position(|reply| reply["transfer"] == "downloaded")
        .unwrap();
    let uploaded = replies
        .iter()
        .position(|reply| reply["upload_result"]["transfer"] == "uploaded")
        .unwrap();
    for (messages, total) in [
        (&replies[..downloaded], 131_083),
        (&replies[downloaded + 1..uploaded], 196_613),
    ] {
        let progress: Vec<_> = messages
            .iter()
            .filter_map(|reply| reply.get("transfer_progress"))
            .collect();
        assert!(
            progress.iter().any(|item| item["copied_bytes"]
                .as_u64()
                .is_some_and(|bytes| (1..total).contains(&bytes))),
            "expected in-flight byte counts before the result: {messages:?}"
        );
        assert!(progress.iter().all(|item| item["total_bytes"] == total));
        assert_eq!(progress.last().unwrap()["copied_bytes"], total);
        assert!(progress
            .windows(2)
            .all(|pair| pair[0]["copied_bytes"].as_u64() < pair[1]["copied_bytes"].as_u64()));
    }
    assert_eq!(fs::read(local.join("download")).unwrap(), download_bytes);
    assert_eq!(fs::read(remote.join("upload")).unwrap(), upload_bytes);
}

#[cfg(target_os = "macos")]
#[tokio::test]
async fn download_review_rejects_a_replaced_folder_and_allows_a_fresh_review() {
    use serde_json::{json, Value};
    use std::{cell::RefCell, fs};

    let fixture = tempfile::tempdir().unwrap();
    let local = fixture.path().join("local");
    let previous = fixture.path().join("previous");
    let remote = fixture.path().join("remote");
    fs::create_dir(&local).unwrap();
    fs::create_dir(&remote).unwrap();
    fs::write(remote.join("notes.txt"), "original").unwrap();
    let review = json!({"review_download": {
        "directory": fs::canonicalize(&remote).unwrap().as_os_str().as_bytes(),
        "name": b"notes.txt",
        "folder": local.as_os_str().as_bytes(),
        "protected": [],
    }});
    let approve = json!({"confirm_download": true});
    let first_review = serde_json::from_value(review.clone()).unwrap();
    let (tx, rx) = mpsc::channel(1);
    let (reply_tx, mut replies) = mpsc::unbounded_channel::<Value>();
    let responses = RefCell::new(None);
    let mut command = Command::new("/usr/libexec/sftp-server");
    command.arg("-R").current_dir(&remote);
    let mut transport = Transport::spawn(command).unwrap();
    let result = timeout(Duration::from_secs(5), async {
        let sftp = transport.connect().await.unwrap();
        let mut upload = UploadActivity::default();
        let browse = browse(&sftp, rx, &mut upload, |reply| {
            let value = serde_json::to_value(reply).unwrap();
            reply_tx.send(value).unwrap();
            Ok(())
        });
        let scenario = async {
            assert!(replies.recv().await.unwrap()["listing"].is_object());
            tx.send(first_review).await.unwrap();
            let preview = replies.recv().await.unwrap();
            assert!(preview["download_preview"].is_object());
            assert!(!local.join("notes.txt").exists());
            fs::rename(&local, &previous).unwrap();
            fs::create_dir(&local).unwrap();
            tx.send(serde_json::from_value(approve.clone()).unwrap())
                .await
                .unwrap();
            let rejected = replies.recv().await.unwrap();
            assert!(rejected["error"]
                .as_str()
                .unwrap()
                .contains("destination folder changed"));
            assert_eq!(fs::read_dir(&local).unwrap().count(), 0);
            assert_eq!(fs::read_dir(&previous).unwrap().count(), 0);
            tx.send(serde_json::from_value(review.clone()).unwrap())
                .await
                .unwrap();
            assert!(replies.recv().await.unwrap()["download_preview"].is_object());
            tx.send(serde_json::from_value(json!({"confirm_download": false})).unwrap())
                .await
                .unwrap();
            assert_eq!(
                replies.recv().await.unwrap(),
                json!({"download_preview": null})
            );
            tx.send(serde_json::from_value(approve.clone()).unwrap())
                .await
                .unwrap();
            assert!(replies.recv().await.unwrap()["error"]
                .as_str()
                .unwrap()
                .contains("Review the source"));
            assert_eq!(fs::read_dir(&local).unwrap().count(), 0);
            tx.send(serde_json::from_value(review).unwrap())
                .await
                .unwrap();
            assert!(replies.recv().await.unwrap()["download_preview"].is_object());
            tx.send(serde_json::from_value(approve).unwrap())
                .await
                .unwrap();
            assert_eq!(replies.recv().await.unwrap()["transfer"], "downloading");
            responses.replace(replies.recv().await);
            drop(tx);
        };
        let (completion, ()) = tokio::join!(browse, scenario);
        completion.unwrap();
    })
    .await;
    transport.stop().await;
    result.expect("the reviewed transfers should finish promptly");
    assert_eq!(responses.into_inner().unwrap()["transfer"], "downloaded");
    assert_eq!(fs::read(local.join("notes.txt")).unwrap(), b"original");
    assert_eq!(fs::read(remote.join("notes.txt")).unwrap(), b"original");
}

#[cfg(target_os = "macos")]
#[tokio::test]
async fn confirmed_download_copies_the_literal_file_and_skips_a_collision() {
    let fixture = tempfile::tempdir().unwrap();
    let local = fixture.path().join("local");
    std::fs::create_dir(&local).unwrap();
    let name = b"- payload *\nline";
    let source = fixture.path().join(OsStr::from_bytes(name));
    let destination = local.join(OsStr::from_bytes(name));
    let payload: Vec<u8> = (0..131_083).map(|index| (index % 113) as u8).collect();
    std::fs::write(&source, &payload).unwrap();
    let mut command = Command::new("/usr/libexec/sftp-server");
    command.arg("-R").current_dir(fixture.path());
    let mut transport = Transport::spawn(command).unwrap();
    let results = timeout(Duration::from_secs(3), async {
        let sftp = transport.connect().await.unwrap();
        let listing = list(&sftp, b".").await.unwrap();
        let request = serde_json::from_value(serde_json::json!({
            "directory": listing.path,
            "name": name,
            "folder": local.as_os_str().as_bytes(),
            "protected": []
        }))
        .unwrap();
        let status = confirmed_download(&sftp, Some(&listing), request, |reply| {
            assert!(matches!(reply, Reply::Transfer(Transfer::Downloading)));
            Ok(())
        })
        .await;
        assert_eq!(status, Ok(Transfer::Downloaded));
        assert_eq!(std::fs::read(&destination).unwrap(), payload);
        std::fs::remove_file(&destination).unwrap();
        let status = download(
            &sftp,
            &listing,
            name,
            &local,
            &[],
            || std::fs::write(&destination, b"existing local file"),
            |_| Ok(()),
        )
        .await;
        assert_eq!(status, Ok(Transfer::Skipped));
    })
    .await;
    transport.stop().await;
    results.expect("local transfer should finish promptly");
    assert_eq!(std::fs::read(&source).unwrap(), payload);
    assert_eq!(std::fs::read(&destination).unwrap(), b"existing local file");
    assert_eq!(std::fs::read_dir(local).unwrap().count(), 1);
}

#[cfg(target_os = "macos")]
#[tokio::test]
async fn rejects_a_remote_row_replaced_by_a_symlink_and_a_protected_folder() {
    let fixture = tempfile::tempdir().unwrap();
    let local = fixture.path().join("local");
    let protected = local.join("private");
    std::fs::create_dir_all(&protected).unwrap();
    let source = fixture.path().join("source");
    std::fs::write(&source, "original").unwrap();
    let mut command = Command::new("/usr/libexec/sftp-server");
    command.arg("-R").current_dir(fixture.path());
    let mut transport = Transport::spawn(command).unwrap();
    let results = timeout(Duration::from_secs(3), async {
        let sftp = transport.connect().await.unwrap();
        let listing = list(&sftp, b".").await.unwrap();
        let status = download(
            &sftp,
            &listing,
            b"source",
            &protected,
            &[&protected],
            || Ok(()),
            |_| Ok(()),
        )
        .await;
        assert_eq!(status, Err("The local destination is protected."));
        std::fs::rename(&source, fixture.path().join("original")).unwrap();
        std::os::unix::fs::symlink("original", &source).unwrap();
        let status = download(
            &sftp,
            &listing,
            b"source",
            &local,
            &[],
            || Ok(()),
            |_| Ok(()),
        )
        .await;
        assert_eq!(
            status,
            Err("The SSH file changed or is no longer a regular file.")
        );
    })
    .await;
    transport.stop().await;
    results.expect("local transfer checks should finish promptly");
    assert!(!local.join("source").exists());
    assert_eq!(std::fs::read_dir(&protected).unwrap().count(), 0);
    assert_eq!(
        std::fs::read(fixture.path().join("original")).unwrap(),
        b"original"
    );
}

#[cfg(target_os = "macos")]
#[tokio::test]
async fn cancelling_the_stalled_download_removes_its_stage_and_preserves_source() {
    let fixture = tempfile::tempdir().unwrap();
    let local = fixture.path().join("local");
    std::fs::create_dir(&local).unwrap();
    let source = fixture.path().join("source");
    std::fs::write(&source, "payload").unwrap();
    let mut command = Command::new("/usr/libexec/sftp-server");
    command.arg("-R").current_dir(fixture.path());
    let mut transport = Transport::spawn(command).unwrap();
    let pid = transport.group;

    let results = timeout(Duration::from_secs(3), async {
        let sftp = transport.connect().await.unwrap();
        let listing = list(&sftp, b".").await.unwrap();
        let (started, staged) = oneshot::channel();
        let operation = download(
            &sftp,
            &listing,
            b"source",
            &local,
            &[],
            || {
                assert_eq!(unsafe { libc::kill(pid, libc::SIGSTOP) }, 0);
                let _ = started.send(());
                Ok(())
            },
            |_| Ok(()),
        );
        // The session similarly drops the transfer future when SSH or the browser closes.
        tokio::select! {
            _ = staged => {}
            result = operation => panic!("stalled transfer completed: {result:?}"),
        }
    })
    .await;
    transport.stop().await;
    results.expect("local transfer should reach the staging phase promptly");
    assert_eq!(unsafe { libc::kill(pid, 0) }, -1);
    assert_eq!(io::Error::last_os_error().raw_os_error(), Some(libc::ESRCH));
    assert_eq!(std::fs::read_dir(&local).unwrap().count(), 0);
    assert_eq!(std::fs::read(source).unwrap(), b"payload");
}

#[cfg(target_os = "macos")]
#[tokio::test]
async fn confirmed_upload_publishes_the_reviewed_file_and_preserves_the_local_source() {
    let fixture = tempfile::tempdir().unwrap();
    let remote = fixture.path().join("remote");
    std::fs::create_dir(&remote).unwrap();
    let name = OsStr::from_bytes(b"- payload *\nline");
    let source = fixture.path().join(name);
    let payload: Vec<u8> = (0..131_083).map(|index| (index % 113) as u8).collect();
    std::fs::write(&source, &payload).unwrap();
    let mut command = Command::new("/usr/libexec/sftp-server");
    command.current_dir(&remote);
    let mut transport = Transport::spawn(command).unwrap();
    let pid = transport.group;
    let results = timeout(Duration::from_secs(3), async {
        let sftp = transport.connect().await.unwrap();
        let listing = list(&sftp, b".").await.unwrap();
        let prepared = Upload::prepare(
            &sftp,
            Some(&listing),
            &listing.path,
            source.as_os_str().as_bytes(),
        )
        .unwrap();
        assert_eq!(std::fs::read_dir(&remote).unwrap().count(), 0);
        let report = UploadActivity::default()
            .run(&sftp, prepared, |_| Ok(()), |_| Ok(()))
            .await;
        assert_eq!(
            report.transfer,
            Some(Transfer::Uploaded),
            "{:?}",
            report.error
        );
        assert_eq!(report.stage, None);
    })
    .await;
    transport.stop().await;
    results.expect("local transfer should finish promptly");
    assert_eq!(unsafe { libc::kill(pid, 0) }, -1);
    assert_eq!(io::Error::last_os_error().raw_os_error(), Some(libc::ESRCH));
    assert_eq!(std::fs::read(&source).unwrap(), payload);
    assert_eq!(std::fs::read(remote.join(name)).unwrap(), payload);
    assert_eq!(std::fs::read_dir(&remote).unwrap().count(), 1);
}

#[cfg(target_os = "macos")]
#[tokio::test]
async fn upload_preserves_a_dangling_destination_link_created_during_the_transfer() {
    let fixture = tempfile::tempdir().unwrap();
    let remote = fixture.path().join("remote");
    std::fs::create_dir(&remote).unwrap();
    let source = fixture.path().join("file");
    std::fs::write(&source, b"upload contents").unwrap();
    let destination = remote.join("file");
    let mut command = Command::new("/usr/libexec/sftp-server");
    command.current_dir(&remote);
    let mut transport = Transport::spawn(command).unwrap();
    let pid = transport.group;
    let result = timeout(Duration::from_secs(3), async {
        let sftp = transport.connect().await.unwrap();
        let listing = list(&sftp, b".").await.unwrap();
        let prepared = Upload::prepare(
            &sftp,
            Some(&listing),
            &listing.path,
            source.as_os_str().as_bytes(),
        )
        .unwrap();
        UploadActivity::default()
            .run(
                &sftp,
                prepared,
                |_| std::os::unix::fs::symlink("absent-target", &destination),
                |_| Ok(()),
            )
            .await
    })
    .await;
    transport.stop().await;
    let report = result.expect("the upload should return the collision promptly");
    assert_eq!(report.transfer, Some(Transfer::Skipped));
    assert_eq!(report.stage, None);
    assert_eq!(std::fs::read(&source).unwrap(), b"upload contents");
    assert_eq!(
        std::fs::read_link(destination).unwrap(),
        Path::new("absent-target")
    );
    assert_eq!(std::fs::read_dir(&remote).unwrap().count(), 1);
    assert_eq!(unsafe { libc::kill(pid, 0) }, -1);
    assert_eq!(io::Error::last_os_error().raw_os_error(), Some(libc::ESRCH));
}

#[cfg(target_os = "macos")]
#[tokio::test]
async fn upload_declines_a_local_source_replaced_after_review() {
    let fixture = tempfile::tempdir().unwrap();
    let remote = fixture.path().join("remote");
    std::fs::create_dir(&remote).unwrap();
    let source = fixture.path().join("file");
    std::fs::write(&source, b"approved bytes").unwrap();
    let mut command = Command::new("/usr/libexec/sftp-server");
    command.current_dir(&remote);
    let mut transport = Transport::spawn(command).unwrap();
    let pid = transport.group;
    let result = timeout(Duration::from_secs(3), async {
        let sftp = transport.connect().await.unwrap();
        let listing = list(&sftp, b".").await.unwrap();
        let prepared = Upload::prepare(
            &sftp,
            Some(&listing),
            &listing.path,
            source.as_os_str().as_bytes(),
        )
        .unwrap();
        let replacement = fixture.path().join("replacement");
        std::fs::write(&replacement, b"different data").unwrap();
        std::fs::rename(replacement, &source).unwrap();
        UploadActivity::default()
            .run(&sftp, prepared, |_| Ok(()), |_| Ok(()))
            .await
    })
    .await;
    transport.stop().await;
    let report = result.expect("source replacement should be detected promptly");
    assert_eq!(report.transfer, None);
    assert_eq!(
        report.error,
        Some("The selected local file changed or is no longer a regular file.")
    );
    assert_eq!(report.stage, None);
    assert_eq!(std::fs::read(&source).unwrap(), b"different data");
    assert_eq!(std::fs::read_dir(&remote).unwrap().count(), 0);
    assert_eq!(unsafe { libc::kill(pid, 0) }, -1);
    assert_eq!(io::Error::last_os_error().raw_os_error(), Some(libc::ESRCH));
}

#[cfg(target_os = "macos")]
#[tokio::test]
async fn canceled_upload_reports_possible_stage_when_creation_was_unacknowledged() {
    let fixture = tempfile::tempdir().unwrap();
    let remote = fixture.path().join("remote");
    std::fs::create_dir(&remote).unwrap();
    let source = fixture.path().join("file");
    std::fs::write(&source, b"upload contents").unwrap();
    let mut command = Command::new("/usr/libexec/sftp-server");
    command.current_dir(&remote);
    let mut transport = Transport::spawn(command).unwrap();
    let pid = transport.group;
    let result = timeout(Duration::from_secs(3), async {
        let sftp = transport.connect().await.unwrap();
        let listing = list(&sftp, b".").await.unwrap();
        let prepared = Upload::prepare(
            &sftp,
            Some(&listing),
            &listing.path,
            source.as_os_str().as_bytes(),
        )
        .unwrap();
        let mut activity = UploadActivity::default();
        let (started, stage_path) = oneshot::channel();
        let announced = tokio::select! {
            stage = stage_path => stage.unwrap(),
            _ = activity.run(&sftp, prepared, |stage| {
                assert_eq!(unsafe { libc::kill(pid, libc::SIGSTOP) }, 0);
                let _ = started.send(stage.as_os_str().as_bytes().to_vec());
                Ok(())
            }, |_| Ok(())) => panic!("upload completed while remote staging was stalled"),
        };
        (announced, activity.finish(&sftp).await)
    })
    .await;
    transport.stop().await;
    let (announced, report) = result.expect("the canceled upload should report its stage promptly");
    assert_eq!(report.transfer, None);
    assert_eq!(
        report.error,
        Some("The SSH upload stopped before publication.")
    );
    assert_eq!(report.stage, Some(announced));
    assert_eq!(std::fs::read(&source).unwrap(), b"upload contents");
    assert_eq!(std::fs::read_dir(&remote).unwrap().count(), 0);
    assert_eq!(unsafe { libc::kill(pid, 0) }, -1);
    assert_eq!(io::Error::last_os_error().raw_os_error(), Some(libc::ESRCH));
}

#[tokio::test]
async fn upload_declines_a_server_without_the_no_clobber_extension() {
    use tokio::io::AsyncWriteExt;

    let fixture = tempfile::tempdir().unwrap();
    let source = fixture.path().join("file");
    std::fs::write(&source, b"upload contents").unwrap();
    let (client, mut server) = tokio::io::duplex(128);
    let (reader, writer) = tokio::io::split(client);
    // A v3 VERSION response containing zero extensions.
    server
        .write_all(&[0, 0, 0, 5, 2, 0, 0, 0, 3])
        .await
        .unwrap();
    let sftp = Sftp::new(writer, reader, Default::default()).await.unwrap();
    let listing = Listing {
        path: b"/remote".to_vec(),
        entries: vec![],
    };
    let result = Upload::prepare(
        &sftp,
        Some(&listing),
        &listing.path,
        source.as_os_str().as_bytes(),
    );
    assert_eq!(
        result.err(),
        Some("This SSH server doesn’t support uploading without replacing existing files.")
    );
    let mut hello = [0; 9];
    server.read_exact(&mut hello).await.unwrap();
    assert_eq!(hello, [0, 0, 0, 5, 1, 0, 0, 0, 3]);
    assert!(timeout(Duration::from_millis(50), server.read_u8())
        .await
        .is_err());
}
