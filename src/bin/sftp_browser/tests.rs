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
    let command = ssh_command("pairfinder-fixture").unwrap();
    let output = Command::new(command.as_std().get_program())
        .args(["-G", "-F"])
        .arg(config)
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
    assert!(ssh_command("-oProxyCommand=anything").is_err());
    assert!(ssh_command("other@host").is_err());
}
