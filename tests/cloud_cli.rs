#![cfg(all(unix, feature = "cloud-browse"))]

use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::process::{Command, Output, Stdio};
use tempfile::TempDir;

const DIGEST: &str = "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824";
const CASE_DISTINCT_REMOTES: &str = r#"[{"name":"Personal","type":"drive"},{"name":"Team Work","type":"drive"},{"name":"personal","type":"drive"}]"#;

struct Fixture(TempDir);

impl Fixture {
    fn new() -> Self {
        let folder = tempfile::tempdir().unwrap();
        let executable = folder.path().join("rclone");
        fs::write(
            &executable,
            r#"#!/bin/sh
if [ "${RCLONE_DRIVE_TOKEN:-}" = team-override ]; then
    case "$1:$2" in
    lsjson:'Personal:'|cat:'Personal:')
        command=$1
        shift 2
        set -- "$command" 'Team Work:Reports' "$@"
        ;;
    esac
fi
if [ "${MOCK_MODE:-}" = inherited-filters ]; then
    [ "${RCLONE_CONFIG:-}" = /fixture/rclone.conf ] &&
        [ "${RCLONE_CONFIG_TEAM_WORK_TYPE:-}" = drive ] &&
        [ "${RCLONE_CA_CERT:-}" = /fixture/ca.pem ] &&
        [ "${HTTPS_PROXY:-}" = http://127.0.0.1:9 ] || exit 3
    case "$1:$2" in
    lsjson:'Team Work:Reports')
        if [ -n "${RCLONE_EXCLUDE:-}${RCLONE_MIN_AGE:-}${RCLONE_METADATA_FILTER:-}${RCLONE_DIRS_ONLY:-}" ]; then
            printf '%s' '[]'
            exit 0
        fi
        ;;
    cat:'Team Work:Reports')
        if [ -n "${RCLONE_FILTER_FROM:-}${RCLONE_EXCLUDE_IF_PRESENT:-}${RCLONE_MAX_SIZE:-}" ]; then
            exit 0
        fi
        ;;
    esac
fi
case "$1:$2" in
listremotes:--json)
    if [ "${RCLONE_CONFIG_EPHEMERAL_TYPE:-}" = drive ]; then
        printf '%s' '[{"name":"Ephemeral","type":"drive"}]'
        exit 0
    fi
    if [ -n "${MOCK_REMOTES:-}" ]; then
        printf '%s' "$MOCK_REMOTES"
    else
        printf '%s' '[{"name":"Personal","type":"drive"},{"name":"Team Work","type":"drive"},{"name":"工作+user@team","type":"drive"},{"name":"Backups","type":"s3","description":"Example\nFake: drive"}]'
    fi
    ;;
config:redacted)
    case "$3" in
    Personal) printf '%s\n' '[Personal]' 'type = drive' 'team_drive = ' 'token = XXX' ;;
    'StraßeDrive'|'STRASSEDRIVE') printf '[%s]\ntype = drive\n' "$3" ;;
    Ephemeral) printf '%s\n' '[Ephemeral]' ;;
    'Team Work')
        if [ "${MOCK_MODE:-}" = unreadable-config ]; then exit 1; fi
        printf '%s\n' '[Team Work]' 'type = drive' 'team_drive = XXX' 'root_folder_id = XXX' 'token = fixture-secret'
        if [ "${MOCK_MODE:-}" = shared-view ]; then printf '%s\n' 'shared_with_me = true'; fi
        if [ "${MOCK_MODE:-}" = preview-scope-downgrade ] && [ -e "$MOCK_TRANSFER_MARKER" ]; then
            printf 'scope = drive.metadata.readonly\n'
        elif [ -n "${MOCK_SCOPE+x}" ]; then
            printf 'scope = %s\n' "$MOCK_SCOPE"
        fi
        ;;
    *) exit 1 ;;
    esac
    ;;
lsjson:'personal:')
    printf '[{"Name":"Shared.txt","ID":"shared","IsDir":false,"Size":5}]'
    ;;
lsjson:'Personal:'|lsjson:'工作+user@team:'|lsjson:'Ephemeral:'|lsjson:'StraßeDrive:'|lsjson:'STRASSEDRIVE:'|lsjson:'Personalɤ:'|lsjson:'personalɤ:')
    printf '[{"Name":"Personal.txt","ID":"personal","IsDir":false,"Size":4}]'
    ;;
lsjson:'Team Work:')
    if [ -n "${MOCK_PARENT_MARKER:-}" ]; then
        : > "$MOCK_PARENT_MARKER"
    fi
    case " $* " in
    *" --drive-root-folder-id reports-id "*)
        printf '%s' '[{"Name":"Live Reports.txt","ID":"live-file-id","IsDir":false,"Size":5}]'
        exit 0
        ;;
    esac
    case "${MOCK_MODE:-}" in
    rebound-during-transfer)
        if [ -e "$MOCK_TRANSFER_MARKER" ]; then id=replacement-id; else id=reports-id; fi
        printf '[{"Name":"Reports","ID":"%s","IsDir":true,"Size":-1}]' "$id"
        ;;
    rebound-during-list)
        if [ -e "$0.child-listed" ]; then id=replacement-id; else id=reports-id; fi
        printf '[{"Name":"Reports","ID":"%s","IsDir":true,"Size":-1}]' "$id"
        ;;
    shared-view)
        case " $* " in
        *" --drive-shared-with-me=false "*) id=reports-id ;;
        *) id=shared-reports-id ;;
        esac
        printf '[{"Name":"Reports","ID":"%s","IsDir":true,"Size":-1}]' "$id"
        ;;
    rebound) printf '%s' '[{"Name":"Reports","ID":"replacement-id","IsDir":true,"Size":-1}]' ;;
    duplicate-dir) printf '[{"Name":"Reports","ID":"reports-id","IsDir":true,"Size":-1},{"Name":"Reports","ID":"other-id","IsDir":true,"Size":-1}]' ;;
    shortcut-dir) printf '%s' '[{"Name":"Reports","ID":"reports-id\tshortcut-id","IsDir":true,"Size":-1}]' ;;
    *) printf '[{"Name":"Reports","ID":"reports-id","IsDir":true,"Size":-1}]' ;;
    esac
    ;;
lsjson:'Team Work:Reports')
    if [ "${MOCK_MODE:-}" = rebound-during-list ]; then
        : > "$0.child-listed"
    fi
    if [ "${MOCK_MODE:-}" = shared-view ]; then
        printf '%s' '[{"Name":"Shared Reports.txt","ID":"shared-file-id","IsDir":false,"Size":5}]'
        exit 0
    fi
    if [ "${MOCK_MODE:-}" = revoked ]; then
        printf 'private diagnostics with credential details\n' >&2
        exit 1
    fi
    if [ "${MOCK_MODE:-}" = oversized-list ]; then
        exec /usr/bin/head -c 2097153 /dev/zero
    fi
    if [ "${MOCK_MODE:-}" = partial-list ]; then
        printf 'ERROR: listing incomplete with private diagnostics\n' >&2
    fi
    if [ -n "${MOCK_SIZE:-}" ]; then
        printf '[{"Name":"%s","ID":"team","IsDir":false,"Size":%s,"MimeType":"%s","Hashes":{"sha256":"%s"}}]' \
            "${MOCK_NAME:-Status.txt}" "$MOCK_SIZE" "${MOCK_MIME-text/plain}" "$MOCK_HASH"
        exit 0
    fi
    printf '[{"Name":"Status.txt","ID":"team","IsDir":false,"Size":5,"MimeType":"text/plain","Hashes":{"sha256":"2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"}}]'
    ;;
cat:'Team Work:Reports')
    case " $* " in
    *" --max-depth 1 --files-from-raw - "*) ;;
    *) exit 2 ;;
    esac
    IFS= read -r name
    [ "$name" = "${MOCK_NAME:-Status.txt}" ] || exit 1
    if [ -n "${MOCK_TRANSFER_MARKER:-}" ]; then
        printf '%s' started > "$MOCK_TRANSFER_MARKER"
    fi
    if [ -n "${MOCK_BODY:-}" ]; then
        while [ "$#" -gt 0 ]; do
            if [ "$1" = --head ]; then exec /usr/bin/head -c "$2" "$MOCK_BODY"; fi
            shift
        done
        exec /bin/cat "$MOCK_BODY"
    fi
    case "${MOCK_MODE:-}" in
    interrupted) printf 'he'; exit 1 ;;
    transfer-revoked)
        printf 'hello'
        printf 'ERROR: access revoked; private credential diagnostics\n' >&2
        ;;
    changed) printf 'wrong' ;;
    oversized-file) printf 'hello world' ;;
    collision) printf 'competitor' > "$MOCK_COLLISION"; printf 'hello' ;;
    waiting) printf '%s' "$$" > "$MOCK_PID_FILE"; exec /bin/sleep 20 ;;
    *) printf 'hello' ;;
    esac
    ;;
*) exit 2 ;;
esac
"#,
        )
        .unwrap();
        fs::set_permissions(executable, fs::Permissions::from_mode(0o700)).unwrap();
        Self(folder)
    }

    fn command(&self, args: &[&str], mode: &str) -> Command {
        let mut command = Command::new(env!("CARGO_BIN_EXE_pairfinder-cloud"));
        command
            .args(args)
            .env("PAIRFINDER_RCLONE", self.0.path().join("rclone"))
            .env_remove("PAIRFINDER_DRIVE_CREATE")
            .env_remove("MOCK_REMOTES")
            .env("MOCK_MODE", mode);
        command
    }

    fn run(&self, args: &[&str], mode: &str) -> (Output, Value) {
        let output = self.command(args, mode).output().unwrap();
        let result = serde_json::from_slice(&output.stdout).unwrap();
        (output, result)
    }
}

fn download_folder_identity(destination: &Path) -> String {
    let folder = rustix::fs::stat(destination).unwrap();
    #[cfg(target_os = "macos")]
    let identity = format!(
        "{}:{}:{}:{}",
        folder.st_dev, folder.st_ino, folder.st_birthtime, folder.st_birthtime_nsec
    );
    #[cfg(not(target_os = "macos"))]
    let identity = format!("{}:{}", folder.st_dev, folder.st_ino);
    identity
}

#[test]
fn opens_the_selected_drive_folder_in_the_configured_view() {
    let fixture = Fixture::new();
    for (mode, id, location, entry) in [
        ("", "reports-id", "shared_drive_folder", "Status.txt"),
        (
            "shared-view",
            "shared-reports-id",
            "shared_with_me",
            "Shared Reports.txt",
        ),
    ] {
        let (_, listing) = fixture.run(&["list", "Team Work", "Reports", id], mode);
        assert_eq!(listing["folderID"], id, "{listing}");
        assert_eq!(listing["location"], location);
        assert_eq!(listing["entries"][0]["name"], entry);
    }
}

#[test]
fn refuses_changed_or_ambiguous_drive_folder_selections() {
    let fixture = Fixture::new();
    for (id, mode) in [
        ("other-id", ""),
        ("reports-id", "rebound"),
        ("reports-id", "duplicate-dir"),
        ("reports-id", "rebound-during-list"),
    ] {
        let (_, reply) = fixture.run(&["list", "Team Work", "Reports", id], mode);
        assert_eq!(
            reply,
            json!({"error": "The selected Google Drive folder changed or is unavailable. Browse its parent and select it again."}),
            "{mode} {id}"
        );
    }
    assert!(fixture.0.path().join("rclone.child-listed").is_file());

    let (_, revoked) = fixture.run(&["list", "Team Work", "Reports", "reports-id"], "revoked");
    assert!(revoked["error"].as_str().unwrap().contains("access"));
    assert!(revoked.get("entries").is_none());
    assert!(revoked.get("folderID").is_none());
}

#[test]
fn reviewed_transfers_reject_a_replaced_drive_folder_even_if_the_file_is_unchanged() {
    let fixture = Fixture::new();
    let destination = fixture.0.path().join("destination");
    fs::create_dir(&destination).unwrap();
    let identity = download_folder_identity(&destination);
    let marker = fixture.0.path().join("read-started");
    let parent_marker = fixture.0.path().join("parent-listed");
    let (_, listing) = fixture.run(&["list", "Team Work", "Reports", "reports-id"], "");
    let folder_id = listing["folderID"].as_str().unwrap();
    let entry = &listing["entries"][0];
    let file = [
        "Team Work",
        "Reports",
        entry["name"].as_str().unwrap(),
        entry["id"].as_str().unwrap(),
        entry["sha256"].as_str().unwrap(),
    ];
    let preview = [&["preview"][..], &file].concat();
    let download = [
        &["download-reviewed"][..],
        &file,
        &[destination.to_str().unwrap(), &identity],
    ]
    .concat();
    let request = |args: &[&str], mode: &str| {
        let output = fixture
            .command(args, mode)
            .env("MOCK_TRANSFER_MARKER", &marker)
            .env("MOCK_PARENT_MARKER", &parent_marker)
            .output()
            .unwrap();
        assert!(output.status.success());
        serde_json::from_slice::<Value>(&output.stdout).unwrap()
    };

    // The provider still resolves the same file in the replacement folder.
    assert_eq!(request(&preview, "rebound")["preview"], "hello");
    assert!(request(&download, "rebound")["downloaded"].is_string());
    assert!(!parent_marker.exists());
    fs::remove_file(destination.join("Status.txt")).unwrap();
    fs::remove_file(&marker).unwrap();

    let pinned_preview = [&preview[..], &[folder_id]].concat();
    let pinned_download = [
        &["download-reviewed-in-folder"][..],
        &download[1..],
        &[folder_id],
    ]
    .concat();
    for (mode, read_started) in [
        ("rebound", false),
        ("rebound-during-list", false),
        ("rebound-during-transfer", true),
    ] {
        for args in [&pinned_preview, &pinned_download] {
            let reply = request(args, mode);
            assert_eq!(
                reply,
                json!({"error": "The selected Google Drive folder changed or is unavailable. Browse its parent and select it again."}),
                "{} {mode}",
                args[0]
            );
            assert_eq!(marker.exists(), read_started, "{} {mode}", args[0]);
            if mode == "rebound-during-list" {
                fs::remove_file(fixture.0.path().join("rclone.child-listed")).unwrap();
            }
            if read_started {
                fs::remove_file(&marker).unwrap();
            }
            assert_eq!(fs::read_dir(&destination).unwrap().count(), 0);
        }
    }

    assert_eq!(request(&pinned_preview, "")["preview"], "hello");
    fs::remove_file(&marker).unwrap();
    let protected_download = [&pinned_download[..], &[destination.to_str().unwrap()]].concat();
    assert_eq!(
        request(&protected_download, ""),
        json!({"error": "The selected local folder is unavailable or protected."})
    );
    assert!(!marker.exists());
    assert!(request(&pinned_download, "")["downloaded"].is_string());
    assert_eq!(fs::read(destination.join("Status.txt")).unwrap(), b"hello");
}

#[test]
fn browses_only_the_selected_drive_and_folder() {
    let fixture = Fixture::new();
    let (_, accounts) = fixture.run(&["accounts"], "");
    assert_eq!(
        accounts,
        json!({"accounts": ["Personal", "Team Work", "工作+user@team"]})
    );
    let (_, personal) = fixture.run(&["list", "Personal", ""], "");
    assert_eq!(personal["entries"][0]["name"], "Personal.txt");
    assert_eq!(personal["location"], "my_drive");
    let (_, unicode) = fixture.run(&["list", "工作+user@team", ""], "");
    assert_eq!(unicode["remote"], "工作+user@team");
    assert!(unicode["location"].is_null());
    let (team_reply, team) = fixture.run(&["list", "Team Work", "Reports"], "");
    assert_eq!(team["entries"].as_array().unwrap().len(), 1);
    assert_eq!(team["entries"][0]["name"], "Status.txt");
    assert_eq!(team["location"], "shared_drive_folder");
    assert!(team.get("folderID").is_none());
    assert!(!String::from_utf8_lossy(&team_reply.stdout).contains("fixture-secret"));
    assert!(team_reply.stderr.is_empty());
    let overridden = fixture
        .command(&["list", "Personal", ""], "")
        .env(
            "RCLONE_CONFIG_PERSONAL_ROOT_FOLDER_ID",
            "an-explicit-override",
        )
        .output()
        .unwrap();
    let overridden: Value = serde_json::from_slice(&overridden.stdout).unwrap();
    assert_eq!(overridden["location"], "configured_folder");
    assert_eq!(overridden["entries"][0]["name"], "Personal.txt");
    let (_, invalid) = fixture.run(&["list", "Team Work", "Reports/../Private"], "");
    assert!(invalid["error"].is_string());
    let (_, unsupported) = fixture.run(&["list", "Backups", ""], "");
    assert!(unsupported["error"]
        .as_str()
        .unwrap()
        .contains("configured"));
    let (output, revoked) = fixture.run(&["list", "Team Work", "Reports"], "revoked");
    assert!(revoked["error"].as_str().unwrap().contains("access"));
    assert!(revoked["entries"].is_null());
    assert!(output.stderr.is_empty());
    let (_, oversized) = fixture.run(&["list", "Team Work", "Reports"], "oversized-list");
    assert!(oversized["error"].as_str().unwrap().contains("size limit"));
    let (output, partial) = fixture.run(&["list", "Team Work", "Reports"], "partial-list");
    assert!(partial["error"]
        .as_str()
        .unwrap()
        .contains("complete folder listing"));
    assert!(partial.get("entries").is_none());
    assert!(output.stderr.is_empty());
}

#[test]
fn case_distinct_drive_remotes_reject_a_shared_environment_override() {
    let fixture = Fixture::new();
    let destination = fixture.0.path().join("destination");
    fs::create_dir(&destination).unwrap();
    let identity = download_folder_identity(&destination);
    let request = |args: &[&str]| {
        let output = fixture
            .command(args, "")
            .env("MOCK_REMOTES", CASE_DISTINCT_REMOTES)
            .env("RCLONE_CONFIG_PERSONAL_TOKEN", "fixture-override")
            .output()
            .unwrap();
        assert!(output.stderr.is_empty());
        assert!(!String::from_utf8_lossy(&output.stdout).contains("fixture-override"));
        serde_json::from_slice::<Value>(&output.stdout).unwrap()
    };

    assert_eq!(
        request(&["accounts"]),
        json!({"accounts": ["Personal", "Team Work", "personal"]})
    );
    for remote in ["Personal", "personal"] {
        let list = request(&["list", remote, ""]);
        let preview = request(&["preview", remote, "", "Shared.txt", "shared", DIGEST]);
        let download = request(&[
            "download-reviewed",
            remote,
            "",
            "Shared.txt",
            "shared",
            DIGEST,
            destination.to_str().unwrap(),
            &identity,
        ]);
        let error = list["error"].as_str().unwrap_or_default();
        assert!(error.contains("Rename"), "{remote}: {list}");
        assert!(error.contains("rclone configuration"), "{remote}: {list}");
        assert_eq!(list, json!({"error": error}));
        assert_eq!(preview, list);
        assert_eq!(download, list);
    }
    assert_eq!(fs::read_dir(&destination).unwrap().count(), 0);

    let (_, expected) = fixture.run(&["list", "Team Work", "Reports"], "");
    assert_eq!(request(&["list", "Team Work", "Reports"]), expected);
    let relay = request(&["relay-list", "Personal", ""]);
    assert_eq!(relay["location"], "my_drive", "{relay}");
}

#[test]
fn case_distinct_drive_remotes_can_be_browsed_without_a_shared_override() {
    let fixture = Fixture::new();
    for (remote, file) in [("Personal", "Personal.txt"), ("personal", "Shared.txt")] {
        let output = fixture
            .command(&["list", remote, ""], "")
            .env("MOCK_REMOTES", CASE_DISTINCT_REMOTES)
            .env(
                "RCLONE_CONFIG_TEAM WORK_ROOT_FOLDER_ID",
                "unrelated-override",
            )
            .output()
            .unwrap();
        let reply: Value = serde_json::from_slice(&output.stdout).unwrap();
        assert_eq!(reply["entries"][0]["name"], file, "{remote}: {reply}");
    }
}

#[test]
fn a_different_backend_can_share_the_selected_drives_environment_override() {
    let fixture = Fixture::new();
    // Go's single-character uppercase of Greek ᾀ is ᾈ. An explicitly
    // empty override still takes precedence over a value in the config file.
    let output = fixture
        .command(&["list", "ᾀDrive", ""], "")
        .env(
            "MOCK_REMOTES",
            r#"[{"name":"ᾀDrive","type":"drive"},{"name":"ᾈDRIVE","type":"s3"}]"#,
        )
        .env("RCLONE_CONFIG_ᾈDRIVE_TEAM_DRIVE", "")
        .output()
        .unwrap();
    let reply: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert!(reply["error"]
        .as_str()
        .unwrap_or_default()
        .contains("shares an rclone environment override"));
}

#[test]
fn unicode_remotes_reject_a_shared_key_spelled_by_older_rclone() {
    let fixture = Fixture::new();
    for remote in ["Personalɤ", "personalɤ"] {
        let output = fixture
            .command(&["list", remote, ""], "")
            .env(
                "MOCK_REMOTES",
                r#"[{"name":"Personalɤ","type":"drive"},{"name":"personalɤ","type":"drive"}]"#,
            )
            // Go's Unicode 15 tables leave ɤ unchanged when uppercasing.
            .env("RCLONE_CONFIG_PERSONALɤ_TOKEN", "fixture-override")
            .output()
            .unwrap();
        let reply: Value = serde_json::from_slice(&output.stdout).unwrap();
        assert!(
            reply["error"]
                .as_str()
                .unwrap_or_default()
                .contains("shares an rclone environment override"),
            "{remote}: {reply}"
        );
    }
}

#[test]
fn remotes_hidden_from_the_picker_can_share_an_environment_key() {
    let fixture = Fixture::new();
    let remote = "s".repeat(128);
    let remotes = json!([
        {"name": remote, "type": "drive"},
        {"name": "ſ".repeat(128), "type": "drive"},
    ]);
    let key = format!("RCLONE_CONFIG_{}_TOKEN", "S".repeat(128));
    let request = |args: &[&str]| {
        let output = fixture
            .command(args, "")
            .env("MOCK_REMOTES", remotes.to_string())
            .env(&key, "fixture-override")
            .output()
            .unwrap();
        serde_json::from_slice::<Value>(&output.stdout).unwrap()
    };
    assert_eq!(request(&["accounts"]), json!({"accounts": [remote]}));
    let reply = request(&["list", &remote, ""]);
    assert!(
        reply["error"]
            .as_str()
            .unwrap_or_default()
            .contains("shares an rclone environment override"),
        "{reply}"
    );
}

#[test]
fn unicode_remotes_with_distinct_environment_keys_can_be_browsed() {
    let fixture = Fixture::new();
    for remote in ["StraßeDrive", "STRASSEDRIVE"] {
        let output = fixture
            .command(&["list", remote, ""], "")
            .env(
                "MOCK_REMOTES",
                r#"[{"name":"StraßeDrive","type":"drive"},{"name":"STRASSEDRIVE","type":"drive"}]"#,
            )
            .env("RCLONE_CONFIG_STRAßEDRIVE_ROOT_FOLDER_ID", "a-folder")
            .output()
            .unwrap();
        let reply: Value = serde_json::from_slice(&output.stdout).unwrap();
        assert_eq!(
            reply["entries"][0]["name"], "Personal.txt",
            "{remote}: {reply}"
        );
    }
}

#[test]
fn drive_location_only_uses_the_selected_remotes_scope() {
    let fixture = Fixture::new();
    for (operation, remote, option, value, expected) in [
        (
            "list",
            "Personal",
            "RCLONE_CONFIG_TEAM WORK_ROOT_FOLDER_ID",
            "team-only-folder",
            "my_drive",
        ),
        (
            "list",
            "Team Work",
            "RCLONE_CONFIG_TEAM-WORK_SHARED_WITH_ME",
            "true",
            "shared_drive_folder",
        ),
        (
            "list",
            "Team Work",
            "RCLONE_CONFIG_TEAM WORK_SHARED_WITH_ME",
            "TRUE",
            "shared_with_me",
        ),
        (
            "list",
            "Team Work",
            "RCLONE_CONFIG_TEAM WORK_ROOT_FOLDER_ID",
            "",
            "shared_drive",
        ),
        (
            "relay-list",
            "Team Work",
            "RCLONE_CONFIG_TEAM WORK_ROOT_FOLDER_ID",
            "",
            "shared_drive_folder",
        ),
    ] {
        let output = fixture
            .command(&[operation, remote, ""], "")
            .env(option, value)
            .output()
            .unwrap();
        let reply: Value = serde_json::from_slice(&output.stdout).unwrap();
        assert_eq!(reply["location"], expected, "{reply}");
    }

    let output = fixture
        .command(&["list", "Ephemeral", ""], "")
        .envs([
            ("RCLONE_CONFIG_EPHEMERAL_TYPE", "drive"),
            ("RCLONE_CONFIG_EPHEMERAL_SHARED_WITH_ME", "true"),
        ])
        .output()
        .unwrap();
    let reply: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(reply["location"], "shared_with_me", "{reply}");
}

#[test]
fn metadata_only_drive_still_lists_files_and_hashes() {
    let fixture = Fixture::new();
    let list = |args: &[&str], scope: &str, override_scope: Option<&str>| {
        let mut command = fixture.command(args, "");
        command
            .env("MOCK_SCOPE", scope)
            .env_remove("RCLONE_CONFIG_TEAM WORK_SCOPE");
        if let Some(override_scope) = override_scope {
            command.env("RCLONE_CONFIG_TEAM WORK_SCOPE", override_scope);
        }
        let output = command.output().unwrap();
        assert!(output.status.success());
        serde_json::from_slice::<Value>(&output.stdout).unwrap()
    };
    let team = ["list", "Team Work", "Reports"];

    for scope in [
        "drive.metadata",
        "drive.metadata.readonly",
        "drive.metadata, drive.metadata.readonly",
    ] {
        let listing = list(&team, scope, None);
        assert_eq!(listing["metadataOnly"], true, "{scope}: {listing}");
        assert_eq!(listing["entries"][0]["name"], "Status.txt");
        assert_eq!(listing["entries"][0]["sha256"], DIGEST);
    }

    for scope in [
        "",
        "drive",
        "drive.readonly",
        "drive.metadata,drive.readonly",
        "drive.metadata.readonly,drive.future",
        "drive.metadata,",
    ] {
        let listing = list(&team, scope, None);
        assert!(listing.get("metadataOnly").is_none(), "{scope}: {listing}");
    }

    let overridden = list(&team, "drive.readonly", Some("drive.metadata"));
    assert_eq!(overridden["metadataOnly"], true);
    let overridden = list(&team, "drive.metadata", Some("drive.readonly"));
    assert!(overridden.get("metadataOnly").is_none());
    let personal = list(
        &["list", "Personal", ""],
        "drive.readonly",
        Some("drive.metadata"),
    );
    assert_eq!(personal["entries"][0]["name"], "Personal.txt");
    assert!(personal.get("metadataOnly").is_none());
    let relay = list(&["relay-list", "Team Work", ""], "drive.metadata", None);
    assert_eq!(relay["entries"][0]["name"], "Reports");
    assert!(relay.get("metadataOnly").is_none());
}

#[test]
fn direct_transfers_recheck_metadata_scope_before_reading_or_staging() {
    let fixture = Fixture::new();
    let destination = fixture.0.path().join("destination");
    fs::create_dir(&destination).unwrap();
    let directory = fs::File::open(&destination).unwrap();
    directory
        .set_modified(std::time::UNIX_EPOCH + std::time::Duration::from_secs(1))
        .unwrap();
    let unchanged = directory.metadata().unwrap().modified().unwrap();
    let identity = download_folder_identity(&destination);
    let source = fixture.0.path().join("source");
    fs::write(&source, b"hello").unwrap();
    let marker = fixture.0.path().join("read-started");

    let request = |args: &[&str], scope: &str, mode: &str| {
        let output = fixture
            .command(args, mode)
            .env("MOCK_SCOPE", scope)
            .env_remove("RCLONE_CONFIG_TEAM WORK_SCOPE")
            .env("MOCK_BODY", &source)
            .env("MOCK_TRANSFER_MARKER", &marker)
            .output()
            .unwrap();
        assert!(output.status.success());
        serde_json::from_slice::<Value>(&output.stdout).unwrap()
    };
    let listing = request(&["list", "Team Work", "Reports"], "drive.readonly", "");
    let entry = &listing["entries"][0];
    let selection = [
        "Team Work",
        "Reports",
        entry["name"].as_str().unwrap(),
        entry["id"].as_str().unwrap(),
        entry["sha256"].as_str().unwrap(),
    ];
    let preview = [&["preview"][..], &selection].concat();
    let folder = destination.to_str().unwrap();
    let download = [&["download"][..], &selection, &[folder]].concat();
    let reviewed = [&["download-reviewed"][..], &selection, &[folder, &identity]].concat();

    for args in [&preview, &download, &reviewed] {
        let reply = request(args, "drive.metadata.readonly", "");
        let error = reply["error"].as_str().unwrap_or_default();
        assert!(error.contains("metadata-only"), "{}: {reply}", args[0]);
        assert!(error.contains("drive.readonly"), "{}: {reply}", args[0]);
        assert!(reply.get("previewUnavailable").is_none());
        assert!(!marker.exists());
        assert_eq!(directory.metadata().unwrap().modified().unwrap(), unchanged);
        assert_eq!(fs::read_dir(&destination).unwrap().count(), 0);
    }

    for (scope, mode) in [
        ("drive", ""),
        ("drive.readonly", ""),
        ("drive.metadata.readonly,drive.readonly", ""),
        ("drive.metadata,drive.future", ""),
        ("drive.metadata", "unreadable-config"),
    ] {
        let reply = request(&preview, scope, mode);
        assert_eq!(reply["preview"], "hello", "{scope} ({mode}): {reply}");
    }
}

#[test]
fn drive_preview_rechecks_content_scope_after_verifying_the_file() {
    let fixture = Fixture::new();
    let source = fixture.0.path().join("source");
    let transfer_marker = fixture.0.path().join("read-started");

    for (description, body) in [("valid text", b"hello"), ("NUL", b"hell\0")] {
        fs::write(&source, body).unwrap();
        let hash = format!("{:x}", Sha256::digest(body));
        let output = fixture
            .command(
                &[
                    "preview",
                    "Team Work",
                    "Reports",
                    "Status.txt",
                    "team",
                    &hash,
                    "reports-id",
                ],
                "preview-scope-downgrade",
            )
            .env("MOCK_SCOPE", "drive.readonly")
            .env_remove("RCLONE_CONFIG_TEAM WORK_SCOPE")
            .env("MOCK_SIZE", body.len().to_string())
            .env("MOCK_HASH", &hash)
            .env("MOCK_BODY", &source)
            .env("MOCK_TRANSFER_MARKER", &transfer_marker)
            .output()
            .unwrap();
        assert!(output.status.success());
        assert!(transfer_marker.exists());
        let reply: Value = serde_json::from_slice(&output.stdout).unwrap();
        assert!(reply.get("preview").is_none(), "{description}: {reply}");
        assert!(
            reply.get("previewUnavailable").is_none(),
            "{description}: {reply}"
        );
        assert!(reply["error"].as_str().unwrap().contains("metadata-only"));
        fs::remove_file(&transfer_marker).unwrap();
    }
}

#[test]
fn drive_wide_credentials_cannot_route_personal_requests_to_the_team_account() {
    let fixture = Fixture::new();
    let destination = fixture.0.path().join("destination");
    fs::create_dir(&destination).unwrap();
    let request = |args: &[&str]| {
        let output = fixture
            .command(args, "")
            .env("RCLONE_DRIVE_TOKEN", "team-override")
            .env("RCLONE_DRIVE_ROOT_FOLDER_ID", "team-folder")
            .output()
            .unwrap();
        serde_json::from_slice::<Value>(&output.stdout).unwrap()
    };

    let personal = request(&["list", "Personal", ""]);
    assert_eq!(personal["entries"][0]["name"], "Personal.txt");
    assert_eq!(personal["location"], "my_drive");
    let team = request(&["list", "Team Work", "Reports"]);
    assert_eq!(team["entries"][0]["name"], "Status.txt");
    assert_eq!(team["location"], "shared_drive_folder");

    let folder = destination.to_str().unwrap();
    let preview = request(&["preview", "Personal", "", "Status.txt", "team", DIGEST]);
    assert!(preview["error"].is_string());
    assert!(preview.get("preview").is_none());
    let download = request(&[
        "download",
        "Personal",
        "",
        "Status.txt",
        "team",
        DIGEST,
        folder,
    ]);
    assert!(download["error"].is_string());
    assert!(download.get("downloaded").is_none());
    assert_eq!(fs::read_dir(&destination).unwrap().count(), 0);

    let preview = request(&[
        "preview",
        "Team Work",
        "Reports",
        "Status.txt",
        "team",
        DIGEST,
    ]);
    assert_eq!(preview["preview"], "hello");
    let download = request(&[
        "download",
        "Team Work",
        "Reports",
        "Status.txt",
        "team",
        DIGEST,
        folder,
    ]);
    let delivered = destination.canonicalize().unwrap().join("Status.txt");
    assert_eq!(download["downloaded"], delivered.to_str().unwrap());
    assert_eq!(fs::read(delivered).unwrap(), b"hello");
}

#[test]
fn shell_filters_do_not_hide_drive_entries_or_change_a_reviewed_transfer() {
    let fixture = Fixture::new();
    let request = |args: &[&str]| {
        let output = fixture
            .command(args, "inherited-filters")
            .envs([
                ("RCLONE_CONFIG", "/fixture/rclone.conf"),
                ("RCLONE_CONFIG_TEAM_WORK_TYPE", "drive"),
                ("RCLONE_CA_CERT", "/fixture/ca.pem"),
                ("HTTPS_PROXY", "http://127.0.0.1:9"),
                ("RCLONE_EXCLUDE", "Status.txt"),
                ("RCLONE_MIN_AGE", "1d"),
                ("RCLONE_METADATA_FILTER", "- *"),
                ("RCLONE_DIRS_ONLY", "true"),
                ("RCLONE_FILTER_FROM", "/fixture/other-filters.txt"),
                ("RCLONE_EXCLUDE_IF_PRESENT", ".ignore"),
                ("RCLONE_MAX_SIZE", "1B"),
            ])
            .output()
            .unwrap();
        serde_json::from_slice::<Value>(&output.stdout).unwrap()
    };

    let listing = request(&["list", "Team Work", "Reports"]);
    assert_eq!(listing["entries"][0]["name"], "Status.txt", "{listing}");
    let preview = request(&[
        "preview",
        "Team Work",
        "Reports",
        "Status.txt",
        "team",
        DIGEST,
    ]);
    assert_eq!(preview["preview"], "hello", "{preview}");

    let destination = fixture.0.path().join("destination");
    fs::create_dir(&destination).unwrap();
    let download = request(&[
        "download",
        "Team Work",
        "Reports",
        "Status.txt",
        "team",
        DIGEST,
        destination.to_str().unwrap(),
    ]);
    assert!(download["downloaded"].is_string(), "{download}");
    assert_eq!(fs::read(destination.join("Status.txt")).unwrap(), b"hello");
}

#[test]
fn previews_and_verifies_a_reviewed_file_without_overwriting() {
    let fixture = Fixture::new();
    let destination = fixture.0.path().join("destination");
    fs::create_dir(&destination).unwrap();
    let target = destination.join("Status.txt");
    let args = ["Team Work", "Reports", "Status.txt", "team", DIGEST];
    let (_, preview) = fixture.run(&[&["preview"][..], &args].concat(), "");
    assert_eq!(preview["preview"], "hello");
    let (_, other_account) = fixture.run(
        &["preview", "Personal", "", "Status.txt", "team", DIGEST],
        "",
    );
    assert!(other_account.get("preview").is_none());
    assert!(other_account["error"].as_str().unwrap().contains("changed"));
    let download = [&["download"][..], &args, &[destination.to_str().unwrap()]].concat();
    for mode in [
        "interrupted",
        "changed",
        "revoked",
        "oversized-file",
        "partial-list",
    ] {
        let (_, failed) = fixture.run(&download, mode);
        assert!(failed["error"].is_string(), "{mode}: {failed}");
        assert_eq!(fs::read_dir(&destination).unwrap().count(), 0);
    }
    let output = fixture
        .command(&download, "collision")
        .env("MOCK_COLLISION", &target)
        .output()
        .unwrap();
    let collision: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert!(collision["error"]
        .as_str()
        .unwrap()
        .contains("already exists"));
    assert_eq!(fs::read(&target).unwrap(), b"competitor");
    assert_eq!(fs::read_dir(&destination).unwrap().count(), 1);
    fs::remove_file(&target).unwrap();
    let (_, completed) = fixture.run(&download, "");
    assert_eq!(
        completed["downloaded"],
        target.canonicalize().unwrap().to_str().unwrap()
    );
    assert_eq!(fs::read(&target).unwrap(), b"hello");
    fs::write(&target, b"preserve").unwrap();
    let (_, refused) = fixture.run(&download, "");
    assert!(refused["error"].is_string());
    assert_eq!(fs::read(&target).unwrap(), b"preserve");
}

#[test]
fn reviewed_download_rejects_a_local_folder_replaced_before_approval() {
    let fixture = Fixture::new();
    let destination = fixture.0.path().join("destination");
    fs::create_dir(&destination).unwrap();
    let identity = download_folder_identity(&destination);
    let source = fixture.0.path().join("source");
    fs::write(&source, b"hello").unwrap();
    let read_marker = fixture.0.path().join("download-started");
    let confirm = || {
        let output = fixture
            .command(
                &[
                    "download-reviewed",
                    "Team Work",
                    "Reports",
                    "Status.txt",
                    "team",
                    DIGEST,
                    destination.to_str().unwrap(),
                    &identity,
                ],
                "",
            )
            .env("MOCK_BODY", &source)
            .env("MOCK_TRANSFER_MARKER", &read_marker)
            .output()
            .unwrap();
        serde_json::from_slice::<Value>(&output.stdout).unwrap()
    };

    let moved = fixture.0.path().join("original-destination");
    fs::rename(&destination, &moved).unwrap();
    fs::create_dir(&destination).unwrap();
    let stopped = confirm();
    assert_eq!(
        stopped,
        json!({"error": "The selected local folder changed. Choose it again to review the download."})
    );
    assert!(!read_marker.exists());
    assert_eq!(fs::read_dir(&destination).unwrap().count(), 0);
    assert_eq!(fs::read_dir(&moved).unwrap().count(), 0);

    fs::remove_dir(&destination).unwrap();
    fs::rename(&moved, &destination).unwrap();
    let completed = confirm();
    let published = destination.join("Status.txt");
    assert_eq!(
        completed["downloaded"],
        published.canonicalize().unwrap().to_str().unwrap()
    );
    assert_eq!(fs::read(published).unwrap(), b"hello");
    assert_eq!(fs::read_dir(&destination).unwrap().count(), 1);
}

#[test]
fn transfer_access_failure_with_matching_bytes_exposes_no_content() {
    let fixture = Fixture::new();
    let (output, preview) = fixture.run(
        &[
            "preview",
            "Team Work",
            "Reports",
            "Status.txt",
            "team",
            DIGEST,
        ],
        "transfer-revoked",
    );
    assert!(preview.get("preview").is_none());
    assert!(preview["error"].as_str().unwrap().contains("access"));
    assert!(preview.get("previewUnavailable").is_none());
    assert!(output.stderr.is_empty());
    assert!(!String::from_utf8_lossy(&output.stdout).contains("private credential"));

    let destination = fixture.0.path().join("destination");
    fs::create_dir(&destination).unwrap();
    let (output, download) = fixture.run(
        &[
            "download",
            "Team Work",
            "Reports",
            "Status.txt",
            "team",
            DIGEST,
            destination.to_str().unwrap(),
        ],
        "transfer-revoked",
    );
    assert!(download.get("downloaded").is_none());
    assert!(download["error"].as_str().unwrap().contains("access"));
    assert!(output.stderr.is_empty());
    assert!(!String::from_utf8_lossy(&output.stdout).contains("private credential"));
    assert_eq!(fs::read_dir(&destination).unwrap().count(), 0);
}

#[test]
fn cloud_text_preview_uses_the_drive_mime_type_and_known_suffixes() {
    let fixture = Fixture::new();
    let transfer_marker = fixture.0.path().join("started");
    for (name, mime_type, is_text) in [
        ("Status.MD", "Application/Octet-Stream", true),
        ("Status.yml", "", true),
        ("Status", "application/json", true),
        ("Status", "application/xml", true),
        ("Status", "text/plain", true),
        ("Status.txt", "image/png", false),
        ("Status.bin", "application/octet-stream", false),
    ] {
        let request = |args: &[&str]| -> Value {
            let output = fixture
                .command(args, "")
                .env("MOCK_SIZE", "5")
                .env("MOCK_HASH", DIGEST)
                .env("MOCK_NAME", name)
                .env("MOCK_MIME", mime_type)
                .env("MOCK_TRANSFER_MARKER", &transfer_marker)
                .output()
                .unwrap();
            serde_json::from_slice(&output.stdout).unwrap()
        };

        let listing = request(&["list", "Team Work", "Reports"]);
        assert_eq!(listing["entries"][0]["text"], is_text, "{listing}");
        let preview = request(&[
            "preview",
            "Team Work",
            "Reports",
            name,
            "team",
            DIGEST,
            "reports-id",
        ]);
        if is_text {
            assert_eq!(preview, json!({"preview": "hello", "truncated": false}));
            fs::remove_file(&transfer_marker).unwrap();
        } else {
            assert!(preview.get("preview").is_none(), "{name}: {preview}");
            assert!(preview["error"].as_str().unwrap().contains("UTF-8"));
            assert_eq!(preview["previewUnavailable"], true, "{name}: {preview}");
            assert!(!transfer_marker.exists(), "Read {name} ({mime_type})");
        }
    }
}

#[test]
fn cloud_preview_rejects_non_text_outside_the_visible_sample() {
    let fixture = Fixture::new();
    let source = fixture.0.path().join("source");
    let transfer_marker = fixture.0.path().join("read-started");
    let mut body = vec![b'a'; 32 * 1024 + 1];
    for (description, byte) in [("NUL", 0), ("invalid UTF-8", 0xff)] {
        *body.last_mut().unwrap() = byte;
        fs::write(&source, &body).unwrap();
        let hash = format!("{:x}", Sha256::digest(&body));
        let preview = |mode| {
            let output = fixture
                .command(
                    &[
                        "preview",
                        "Team Work",
                        "Reports",
                        "Status.txt",
                        "team",
                        &hash,
                        "reports-id",
                    ],
                    mode,
                )
                .env("MOCK_SIZE", body.len().to_string())
                .env("MOCK_HASH", &hash)
                .env("MOCK_BODY", &source)
                .env("MOCK_TRANSFER_MARKER", &transfer_marker)
                .output()
                .unwrap();
            assert!(output.status.success());
            serde_json::from_slice::<Value>(&output.stdout).unwrap()
        };

        let moved = preview("rebound-during-transfer");
        assert!(transfer_marker.exists());
        assert_eq!(
            moved,
            json!({"error": "The selected Google Drive folder changed or is unavailable. Browse its parent and select it again."}),
            "{description}"
        );

        let result = preview("");
        assert!(result.get("preview").is_none(), "Accepted {description}");
        assert!(result["error"].as_str().unwrap().contains("UTF-8"));
        assert_eq!(
            result["previewUnavailable"], true,
            "{description}: {result}"
        );
        fs::remove_file(&transfer_marker).unwrap();
    }
}

#[test]
fn cloud_preview_returns_only_a_verified_sample_of_the_reviewed_revision() {
    let fixture = Fixture::new();
    let source = fixture.0.path().join("source");
    let transfer_marker = fixture.0.path().join("started");
    let expected_sample = "a".repeat(32 * 1024 - 1);
    let original = format!("{expected_sample}é\nReviewed tail\n");
    let hash = format!("{:x}", Sha256::digest(original.as_bytes()));
    let preview = |reviewed_size: usize| -> Value {
        let output = fixture
            .command(
                &[
                    "preview",
                    "Team Work",
                    "Reports",
                    "Status.txt",
                    "team",
                    &hash,
                ],
                "",
            )
            .env("MOCK_SIZE", reviewed_size.to_string())
            .env("MOCK_HASH", &hash)
            .env("MOCK_BODY", &source)
            .env("MOCK_TRANSFER_MARKER", &transfer_marker)
            .output()
            .unwrap();
        serde_json::from_slice(&output.stdout).unwrap()
    };

    // A short preview must not succeed when the prefix matches but its reviewed
    // revision does not. This fixture keeps the listing metadata constant.
    fs::write(&source, original.replace("Reviewed", "Modified")).unwrap();
    let changed = preview(original.len());
    assert!(changed.get("preview").is_none());
    assert!(changed["error"].as_str().unwrap().contains("changed"));
    assert!(changed.get("previewUnavailable").is_none());

    fs::write(&source, format!("{original}extra")).unwrap();
    let grew = preview(original.len());
    assert!(grew.get("preview").is_none());
    assert!(grew["error"].as_str().unwrap().contains("size limit"));
    assert!(grew.get("previewUnavailable").is_none());

    fs::write(&source, &original).unwrap();
    let reviewed = preview(original.len());
    assert_eq!(reviewed["preview"], expected_sample);
    assert_eq!(reviewed["truncated"], true);

    fs::remove_file(&transfer_marker).unwrap();
    let too_large = preview(8 * 1024 * 1024 + 1);
    assert!(too_large["error"].as_str().unwrap().contains("8 MiB"));
    assert_eq!(too_large["previewUnavailable"], true);
    assert!(
        !transfer_marker.exists(),
        "an oversized preview started a download"
    );
}

#[test]
fn cancelling_preview_or_download_reaps_the_bridge_and_removes_any_stage() {
    let fixture = Fixture::new();
    let destination = fixture.0.path().join("destination");
    fs::create_dir(&destination).unwrap();
    for operation in ["preview", "download"] {
        let pid_file = fixture.0.path().join(format!("{operation}.pid"));
        let mut args = vec![
            operation,
            "Team Work",
            "Reports",
            "Status.txt",
            "team",
            DIGEST,
        ];
        if operation == "download" {
            args.push(destination.to_str().unwrap());
        }
        let child = fixture
            .command(&args, "waiting")
            .env("MOCK_PID_FILE", &pid_file)
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        let bridge = (0..200).find_map(|_| {
            std::thread::sleep(std::time::Duration::from_millis(10));
            fs::read_to_string(&pid_file).ok()?.parse::<i32>().ok()
        });
        unsafe { libc::kill(child.id() as i32, libc::SIGTERM) };
        let output = child.wait_with_output().unwrap();
        let bridge = bridge.expect("the fixture entered the transfer");
        assert_eq!(unsafe { libc::kill(bridge, 0) }, -1, "bridge still exists");
        assert!(output.stdout.is_empty());
        assert_eq!(fs::read_dir(&destination).unwrap().count(), 0);
        let (_, personal) = fixture.run(&["list", "Personal", ""], "");
        assert_eq!(personal["entries"][0]["name"], "Personal.txt");
    }
}

#[test]
fn browses_the_same_drive_folder_that_can_be_saved_for_relay() {
    let fixture = Fixture::new();
    let (_, shared) = fixture.run(&["list", "Team Work", "Reports"], "shared-view");
    assert_eq!(shared["location"], "shared_with_me");
    assert_eq!(shared["entries"][0]["name"], "Shared Reports.txt");

    let (_, root) = fixture.run(&["relay-list", "Team Work", ""], "shared-view");
    assert_eq!(root["location"], "shared_drive_folder");
    assert_eq!(root["entries"][0]["id"], "reports-id");

    let selected_id = root["entries"][0]["id"].as_str().unwrap();
    let open = ["relay-list", "Team Work", "Reports", selected_id];
    let (_, listing) = fixture.run(&open, "shared-view");
    assert_eq!(listing["destinationID"], "reports-id");
    assert_eq!(listing["entries"][0]["name"], "Live Reports.txt");

    let (_, rebound) = fixture.run(&open, "rebound");
    assert_eq!(
        rebound,
        json!({"error":"The Google Drive folder changed. Browse the destination and select it again."})
    );
}

#[test]
fn relay_destination_is_saved_by_provider_folder_id() {
    let fixture = Fixture::new();
    let (_, listing) = fixture.run(&["relay-list", "Team Work", "Reports"], "");
    let viewed_id = listing["destinationID"].as_str().unwrap();
    let save = ["relay-destination", "Team Work", "Reports", viewed_id];
    let (_, saved) = fixture.run(&save, "");
    assert_eq!(saved["destinationID"], "reports-id");
    let (_, rebound) = fixture.run(&save, "rebound");
    assert_eq!(
        rebound,
        json!({"error":"The Google Drive folder changed. Browse the destination and select it again."})
    );
    let (_, unreviewed) = fixture.run(&["relay-destination", "Team Work", "Reports"], "");
    assert!(unreviewed["error"].is_string());
    let (_, duplicate) = fixture.run(&save, "duplicate-dir");
    assert!(duplicate["error"].is_string());
    let (_, shortcut) = fixture.run(&save, "shortcut-dir");
    assert!(shortcut["error"].is_string());
}

#[test]
fn relay_discovery_and_destination_use_the_same_config_file_remotes() {
    let fixture = Fixture::new();
    for (args, expected) in [
        (&["accounts"][..], json!({"accounts": ["Ephemeral"]})),
        (
            &["relay-accounts"][..],
            json!({"accounts": ["Personal", "Team Work", "工作+user@team"]}),
        ),
        (
            &["relay-destination", "Team Work", "Reports", "reports-id"][..],
            json!({"destinationID": "reports-id"}),
        ),
        (
            &["relay-destination", "Ephemeral", "Reports", "reports-id"][..],
            json!({"error": "The selected Google Drive remote is no longer configured in rclone."}),
        ),
    ] {
        let output = fixture
            .command(args, "")
            .env("RCLONE_CONFIG_EPHEMERAL_TYPE", "drive")
            .output()
            .unwrap();
        let reply: Value = serde_json::from_slice(&output.stdout).unwrap();
        assert_eq!(reply, expected, "{args:?}");
    }
}

#[test]
fn rejects_local_source_and_unreviewed_relay() {
    let fixture = Fixture::new();
    let file = fixture.0.path().canonicalize().unwrap().join("report.txt");
    fs::write(&file, b"hello").unwrap();
    let output = fixture
        .command(
            &[
                "relay-review",
                "Team Work",
                "Reports",
                "reports-id",
                file.to_str().unwrap(),
                "0123456789abcdef0123456789abcdef",
            ],
            "",
        )
        .env("PAIRFINDER_DRIVE_CREATE", "/usr/bin/true")
        .output()
        .unwrap();
    let response: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert!(response["error"]
        .as_str()
        .unwrap()
        .contains("mounted SMB share"));
    assert!(response["copyName"].is_null());
    assert_eq!(fs::read(file).unwrap(), b"hello");
}

#[test]
fn drive_relay_requires_a_create_only_review_and_an_executable_helper() {
    let fixture = Fixture::new();
    let built_adapter = Path::new(env!("CARGO_BIN_EXE_pairfinder-cloud"));
    let bundle = TempDir::new_in(built_adapter.parent().unwrap()).unwrap();
    let bundle_helpers = bundle.path();
    let adapter = bundle_helpers.join("pairfinder-cloud");
    // A parallel spawn can inherit a copy's writable descriptor until exec.
    fs::hard_link(built_adapter, &adapter).unwrap();
    let source = fixture.0.path().join("report.txt");
    fs::write(&source, b"hello").unwrap();
    let common = [
        "Team Work",
        "Reports",
        "reports-id",
        source.to_str().unwrap(),
        "0123456789abcdef0123456789abcdef",
    ];
    let run = |operation: &str, extra: &[&str], override_path: Option<&Path>| -> Value {
        let mut command = Command::new(&adapter);
        command
            .arg(operation)
            .args(common)
            .args(extra)
            .env("PAIRFINDER_RCLONE", fixture.0.path().join("rclone"))
            .env_remove("PAIRFINDER_DRIVE_CREATE");
        if let Some(path) = override_path {
            command.env("PAIRFINDER_DRIVE_CREATE", path);
        }
        serde_json::from_slice(&command.output().unwrap().stdout).unwrap()
    };

    let review = || run("relay-review", &[], None);
    assert!(review()["error"]
        .as_str()
        .unwrap()
        .contains("upload helper"));
    let sibling = bundle_helpers.join("pairfinder-drive-create");
    fs::write(&sibling, "#!/bin/sh\nexit 1\n").unwrap();
    assert!(review()["error"]
        .as_str()
        .unwrap()
        .contains("upload helper"));
    fs::set_permissions(&sibling, fs::Permissions::from_mode(0o700)).unwrap();
    // Discovery passes the helper check and reaches the real local-source rejection.
    assert!(review()["error"]
        .as_str()
        .unwrap()
        .contains("mounted SMB share"));
    let invalid = run(
        "relay-review",
        &[],
        Some(Path::new("./pairfinder-drive-create")),
    );
    assert!(invalid["error"].as_str().unwrap().contains("upload helper"));
    let override_path = bundle_helpers.join("custom-drive-create");
    fs::rename(&sibling, &override_path).unwrap();
    let explicit = run("relay-review", &[], Some(&override_path));
    assert!(explicit["error"]
        .as_str()
        .unwrap()
        .contains("mounted SMB share"));

    let upload_args = [DIGEST, "5", "--create-only", DIGEST];
    let missing = run("relay-upload", &upload_args, None);
    assert!(missing["error"].as_str().unwrap().contains("upload helper"));
    for args in [&upload_args[..2], &upload_args[..3]] {
        let legacy = run("relay-upload", args, Some(&override_path));
        assert!(legacy["error"]
            .as_str()
            .unwrap()
            .contains("Review the SMB file again"));
    }
}
