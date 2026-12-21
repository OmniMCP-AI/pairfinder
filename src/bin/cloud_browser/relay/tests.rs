use super::*;
use std::ffi::OsString;
use tokio::signal::unix::{signal, SignalKind};

const NONCE: &str = "0123456789abcdef0123456789abcdef";
const NAME: &str = "PairFinder-0123456789abcdef0123456789abcdef-report.txt";
const IDENTITY: &str = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const DIGEST: &str = "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824";

struct Fixture {
    directory: tempfile::TempDir,
    source: String,
    bridge: Bridge,
}

impl Fixture {
    fn new() -> Self {
        let directory = tempfile::tempdir().unwrap();
        let source = directory.path().join("report.txt");
        fs::write(&source, b"hello").unwrap();
        let rclone = directory.path().join("rclone");
        let source_worker = directory.path().join("source");
        fs::write(
            &source_worker,
            format!(
                r#"#!/bin/sh
touch "$2.contacted"
[ -f "$2" ] || exit 1
if [ "$#" = 2 ]; then
    printf '%s' '{{"identity":"{IDENTITY}","size":5}}'
else
    [ "$3" = {IDENTITY} ] && [ "$4" = 5 ] || exit 1
    mode_file="$(dirname -- "$0")/mode"
    if [ "$(cat "$mode_file")" = changed-write-scope ]; then
        printf '%s' read-only > "$mode_file"
    fi
    exec /bin/cat "$2"
fi
"#
            ),
        )
        .unwrap();
        fs::write(&rclone, format!(r#"#!/bin/sh
set -eu
cd -- "$(dirname -- "$0")"
mode=$(cat mode)
case "$1:$2" in
listremotes:--json)
    printf '%s' '[{{"name":"Team Work","type":"drive"}}]'
    ;;
config:redacted)
    printf '%s\n' '[Team Work]' 'type = drive'
    case "$mode" in
    read-only) printf '%s\n' 'scope = drive.readonly, drive.metadata.readonly' ;;
    mixed-scopes) printf '%s\n' 'scope = drive.readonly, drive.file' ;;
    esac
    ;;
rc:--loopback)
    [ "$3" = config/paths ] || exit 4
    printf '{{"config":"%s/rclone.conf"}}' "$PWD"
    ;;
backend:query)
    [ "$3" = 'Team Work:' ] && [ "$4" = "'reports-id' in parents and trashed = false and name = '{NAME}'" ] || exit 4
    case "$mode" in
    revoked) exit 1 ;;
    incomplete-search) printf '%s\n' 'ERROR : search result INCOMPLETE' >&2 ;;
    collision)
        printf '%s' '[{{"id":"existing-id","name":"{NAME}","mimeType":"text/plain","parents":["reports-id"]}}]'
        exit 0
        ;;
    native-document)
        printf '%s' '[{{"id":"document-id","name":"{NAME}","mimeType":"application/vnd.google-apps.document","parents":["reports-id"]}}]'
        exit 0
        ;;
    esac
    if [ -f concurrent-entry ]; then
        printf '%s' '[{{"id":"concurrent-id","name":"{NAME}","mimeType":"text/plain","parents":["reports-id"]}}]'
        exit 0
    fi
    if [ ! -f uploaded ]; then
        printf '%s' 'null'
        exit 0
    fi
    object_id=uploaded-id
    parent=reports-id
    digest={DIGEST}
    marker=$(cat upload-marker)
    case "$mode" in
    wrong-hash) digest= ;;
    wrong-parent) parent=other-folder ;;
    replacement) object_id=replacement-id; marker= ;;
    esac
    row=$(printf '{{"id":"%s","name":"{NAME}","mimeType":"text/plain","parents":["%s"],"size":"5","sha256Checksum":"%s","properties":{{"pairfinder-relay-id":"%s"}}}}' "$object_id" "$parent" "$digest" "$marker")
    if [ "$mode" = incomplete-verification ]; then
        printf '%s\n' 'ERROR : search result INCOMPLETE' >&2
    fi
    if [ "$mode" = duplicate ]; then
        printf '[%s,{{"id":"concurrent-id","name":"{NAME}","mimeType":"text/plain","parents":["reports-id"]}}]' "$row"
    else
        printf '[%s]' "$row"
    fi
    ;;
lsjson:'Team Work:')
    if [ "$mode" = incomplete-folder ]; then
        printf '%s\n' 'ERROR : search result INCOMPLETE' >&2
    fi
    if [ "$mode" = rebound-folder ]; then
        printf '%s' '[{{"Name":"Reports","ID":"replacement-id","IsDir":true,"Size":-1}}]'
        exit 0
    fi
    printf '%s' '[{{"Name":"Reports","ID":"reports-id","IsDir":true,"Size":-1}}]'
    ;;
copyto:*)
    touch stock-upload
    [ "$3" = 'Team Work:{NAME}' ] && [ "$4" = --drive-root-folder-id ] && [ "$5" = reports-id ]
    case " $* " in
    *" --ignore-existing --error-on-no-transfer --immutable "*) ;;
    *) exit 3 ;;
    esac
    # Both rclone's command and object-copy layers can repeat the write.
    for setting in retries low-level-retries; do
        case " $* " in
        *" --$setting=1 "*) ;;
        *) exit 3 ;;
        esac
    done
    if [ "$mode" = configured-scope ]; then
        # A remote configured to show starred or shared files searches
        # outside the reviewed parent unless copyto disables those views.
        for setting in shared-with-me starred-only trashed-only; do
            case " $* " in
            *" --drive-$setting=false "*) ;;
            *) printf 'replaced' > out-of-scope-file; exit 1 ;;
            esac
        done
    fi
    case "$mode" in
    collision|native-document|revoked) touch invalid-write; exit 1 ;;
    late-collision|late-collision-unknown)
        printf '%s' 'another writer wrote this' > concurrent-entry
        if [ "$mode" = late-collision ]; then exit 9; else exit 1; fi
        ;;
    skipped) exit 9 ;;
    interrupted) exit 1 ;;
    waiting)
        if [ -f upload-pid ]; then
            touch concurrent-write
            exit 1
        fi
        printf '%s' "$2" > staged-path
        printf '%s' "$$" > upload-pid
        exec /bin/sleep 15
        ;;
    esac
    printf '%s' "$2" > staged-path
    for arg in "$@"; do
        case "$arg" in
        pairfinder-relay-id=*) printf '%s' "${{arg#*=}}" > upload-marker ;;
        esac
    done
    /bin/cp "$2" uploaded
    if [ "$mode" = committed-before-disconnect ]; then
        printf '%s\n' '{NAME}' >> upload-attempts
        exit 1
    fi
    ;;
*) exit 2 ;;
esac
"#)).unwrap();
        for executable in [&rclone, &source_worker] {
            fs::set_permissions(executable, fs::Permissions::from_mode(0o700)).unwrap();
        }
        let bridge = Bridge {
            executable: rclone,
            create_helper: None,
            source_fixture: Some(source_worker),
            terminate: signal(SignalKind::terminate()).unwrap(),
            interrupt: signal(SignalKind::interrupt()).unwrap(),
        };
        Self {
            directory,
            source: source.to_str().unwrap().to_owned(),
            bridge,
        }
    }

    fn enable_create_only(&mut self) {
        let helper = self.directory.path().join("create-only");
        fs::write(
            &helper,
            format!(
                r#"#!/bin/sh
set -eu
cd -- "$(dirname -- "$0")"
[ "$#" = 6 ] && [ "$1" = "$PWD/rclone.conf" ] && [ "$2" = 'Team Work' ] && [ "$3" = reports-id ] && [ "$4" = '{NAME}' ]
printf '%s' "$5" > upload-marker
printf '%s' "$6" > staged-path
mode=$(cat mode)
case "$mode" in
waiting)
    printf '%s' "$$" > upload-pid
    exec /bin/sleep 15
    ;;
create-failed) exit 1 ;;
esac
/bin/cp "$6" uploaded
if [ "$mode" = committed-before-disconnect ]; then exit 1; fi
"#
            ),
        )
        .unwrap();
        fs::set_permissions(&helper, fs::Permissions::from_mode(0o700)).unwrap();
        self.bridge.create_helper = Some(helper);
    }

    fn prepare(&self, mode: &str) {
        let _ = fs::remove_file(self.directory.path().join("uploaded"));
        let _ = fs::remove_file(self.directory.path().join("concurrent-entry"));
        fs::write(self.directory.path().join("mode"), mode).unwrap();
    }

    fn arguments(&self, operation: &str) -> Vec<OsString> {
        [
            operation,
            "Team Work",
            "Reports",
            "reports-id",
            &self.source,
            NONCE,
        ]
        .into_iter()
        .map(OsString::from)
        .collect()
    }

    fn upload_arguments(&self) -> Vec<OsString> {
        let mut args = self.arguments("relay-upload");
        args.extend([IDENTITY.into(), "5".into()]);
        args
    }
}

async fn assert_upload_uses_reviewed_folder(fixture: &mut Fixture) {
    fixture.prepare("configured-scope");
    let existing = fixture.directory.path().join("out-of-scope-file");
    fs::write(&existing, "contents outside the reviewed folder").unwrap();
    let result = fixture.bridge.request(&fixture.upload_arguments()).await;
    assert_eq!(
        fs::read_to_string(existing).unwrap(),
        "contents outside the reviewed folder"
    );
    assert_eq!(result.unwrap(), json!({"uploaded": NAME}));
}

async fn assert_late_collision_requires_skipped_upload_and_scoped_match(fixture: &mut Fixture) {
    let upload = fixture.upload_arguments();
    for (mode, expected) in [
        ("late-collision", COLLISION),
        ("late-collision-unknown", UNCERTAIN),
        ("skipped", UNCERTAIN),
    ] {
        fixture.prepare(mode);
        assert_eq!(
            fixture.bridge.request(&upload).await.unwrap_err(),
            expected,
            "{mode}"
        );
        assert!(!fixture.directory.path().join("uploaded").exists());
    }
}

async fn assert_interrupted_copy_name_can_be_checked_without_the_source(fixture: &mut Fixture) {
    fixture.prepare("committed-before-disconnect");
    let upload = fixture.upload_arguments();
    assert_eq!(
        fixture.bridge.request(&upload).await.unwrap_err(),
        UNCERTAIN
    );
    assert_eq!(
        fs::read_to_string(fixture.directory.path().join("upload-attempts")).unwrap(),
        format!("{NAME}\n")
    );

    // The NAS can still be offline when the user checks Drive.
    fs::remove_file(&fixture.source).unwrap();
    let check = fixture.arguments("relay-check");
    assert_eq!(
        fixture.bridge.request(&check).await.unwrap(),
        json!({"copyName": NAME, "copyMatches": 1})
    );
    assert_eq!(
        fs::read(fixture.directory.path().join("uploaded")).unwrap(),
        b"hello"
    );

    fs::write(fixture.directory.path().join("mode"), "duplicate").unwrap();
    assert_eq!(
        fixture.bridge.request(&check).await.unwrap(),
        json!({"copyName": NAME, "copyMatches": 2})
    );

    for (mode, error) in [
        ("revoked", super::super::ACCESS),
        ("rebound-folder", DESTINATION_CHANGED),
        ("incomplete-verification", DRIVE_CHECK_FAILED),
    ] {
        fs::write(fixture.directory.path().join("mode"), mode).unwrap();
        assert_eq!(fixture.bridge.request(&check).await.unwrap_err(), error);
    }

    fixture.prepare("");
    assert_eq!(
        fixture.bridge.request(&check).await.unwrap(),
        json!({"copyName": NAME, "copyMatches": 0})
    );
    assert!(!fixture.directory.path().join("uploaded").exists());
    fs::write(&fixture.source, b"hello").unwrap();
}

async fn assert_read_only_remote_cannot_be_used_for_a_relay_write(fixture: &mut Fixture) {
    fixture.prepare("read-only");
    let destination =
        ["relay-destination", "Team Work", "Reports", "reports-id"].map(OsString::from);
    let review = fixture.arguments("relay-review");
    let upload = fixture.upload_arguments();
    let explanation = "This Google Drive remote is configured for read-only access. Choose a remote configured for uploads.";
    for args in [&destination[..], &review, &upload] {
        assert_eq!(fixture.bridge.request(args).await, Err(explanation));
    }
    assert!(!Path::new(&format!("{}.contacted", fixture.source)).exists());
    assert_eq!(fs::read(&fixture.source).unwrap(), b"hello");
    assert!(!fixture.directory.path().join("uploaded").exists());

    let browse = ["relay-list", "Team Work", ""].map(OsString::from);
    let listing = fixture.bridge.request(&browse).await.unwrap();
    assert_eq!(listing["entries"][0]["id"], "reports-id");
    let check = fixture.arguments("relay-check");
    assert_eq!(
        fixture.bridge.request(&check).await.unwrap(),
        json!({"copyName": NAME, "copyMatches": 0})
    );

    fixture.prepare("mixed-scopes");
    assert_eq!(
        fixture.bridge.request(&destination).await.unwrap(),
        json!({"destinationID": "reports-id"})
    );

    fixture.prepare("changed-write-scope");
    assert_eq!(fixture.bridge.request(&upload).await, Err(explanation));
    assert!(!fixture.directory.path().join("uploaded").exists());
}

#[tokio::test]
async fn verifies_a_reviewed_relay_and_reports_uncertain_outcomes() {
    // Cancellation sends a process-wide signal. Run the relay cases together
    // so it cannot interrupt another fixture's command.
    let mut fixture = Fixture::new();
    assert_read_only_remote_cannot_be_used_for_a_relay_write(&mut fixture).await;
    assert_upload_uses_reviewed_folder(&mut fixture).await;
    assert_late_collision_requires_skipped_upload_and_scoped_match(&mut fixture).await;
    assert_interrupted_copy_name_can_be_checked_without_the_source(&mut fixture).await;
    fixture.prepare("");
    let review = fixture.arguments("relay-review");
    assert_eq!(
        fixture.bridge.request(&review).await.unwrap(),
        json!({"copyName":NAME,"size":5,"maxUpload":536870912,"sourceIdentity":IDENTITY,"createOnly":false})
    );
    assert!(!fixture.directory.path().join("uploaded").exists());

    let upload = fixture.upload_arguments();
    fixture.prepare("rebound-folder");
    for args in [&review, &upload] {
        let error = fixture.bridge.request(args).await.unwrap_err();
        assert_eq!(error, DESTINATION_CHANGED);
    }
    assert!(!fixture.directory.path().join("uploaded").exists());

    for mode in ["incomplete-folder", "incomplete-search"] {
        fixture.prepare(mode);
        let error = fixture.bridge.request(&review).await.unwrap_err();
        assert!(error.contains("couldn’t verify"), "{mode}: {error}");
        let error = fixture.bridge.request(&upload).await.unwrap_err();
        assert!(error.contains("couldn’t verify"), "{mode}: {error}");
        assert!(!fixture.directory.path().join("uploaded").exists());
    }
    fixture.prepare("native-document");
    let error = fixture.bridge.request(&review).await.unwrap_err();
    assert!(error.contains("already exists"));
    let error = fixture.bridge.request(&upload).await.unwrap_err();
    assert!(error.contains("already exists"));
    assert!(!fixture.directory.path().join("invalid-write").exists());

    fixture.prepare("");
    assert_eq!(
        fixture.bridge.request(&upload).await.unwrap(),
        json!({"uploaded": NAME})
    );
    assert_eq!(
        fs::read(fixture.directory.path().join("uploaded")).unwrap(),
        b"hello"
    );
    assert_eq!(fs::read(&fixture.source).unwrap(), b"hello");

    for mode in [
        "collision",
        "revoked",
        "interrupted",
        "duplicate",
        "incomplete-verification",
        "wrong-hash",
        "wrong-parent",
        "replacement",
    ] {
        fixture.prepare(mode);
        let error = fixture.bridge.request(&upload).await.unwrap_err();
        match mode {
            "collision" => assert!(error.contains("already exists")),
            "duplicate" => assert!(error.contains("more than one match"), "{error}"),
            "revoked" => assert!(error.contains("access")),
            _ => assert!(error.contains("could not be confirmed")),
        }
        assert_eq!(fs::read(&fixture.source).unwrap(), b"hello");
        assert!(!fixture.directory.path().join("invalid-write").exists());
    }
    let staged = fs::read_to_string(fixture.directory.path().join("staged-path")).unwrap();
    assert!(!Path::new(&staged).parent().unwrap().exists());

    assert_cancellation(&mut fixture).await;
    assert_create_only_relay(&mut fixture).await;
}

async fn assert_cancellation(fixture: &mut Fixture) {
    let mut upload = fixture.upload_arguments();
    if fixture.bridge.create_helper.is_some() {
        upload.push("--create-only".into());
    }
    fixture.prepare("waiting");
    let pid_file = fixture.directory.path().join("upload-pid");
    let _ = fs::remove_file(&pid_file);
    let mut second = Bridge {
        executable: fixture.bridge.executable.clone(),
        create_helper: fixture.bridge.create_helper.clone(),
        source_fixture: fixture.bridge.source_fixture.clone(),
        terminate: signal(SignalKind::terminate()).unwrap(),
        interrupt: signal(SignalKind::interrupt()).unwrap(),
    };
    let send_cancellation = async {
        loop {
            if let Some(pid) = fs::read_to_string(&pid_file)
                .ok()
                .and_then(|pid| pid.parse::<i32>().ok())
            {
                let error = second.request(&upload).await.unwrap_err();
                assert!(error.contains("already being sent"), "{error}");
                assert!(!fixture.directory.path().join("concurrent-write").exists());
                assert_eq!(unsafe { libc::raise(libc::SIGTERM) }, 0);
                break pid;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    };
    let (result, upload_pid) = tokio::time::timeout(Duration::from_secs(5), async {
        tokio::join!(fixture.bridge.request(&upload), send_cancellation)
    })
    .await
    .unwrap();
    assert_eq!(result.unwrap_err(), CANCELLED_UPLOAD);
    assert_eq!(unsafe { libc::kill(upload_pid, 0) }, -1);
    let staged = fs::read_to_string(fixture.directory.path().join("staged-path")).unwrap();
    assert!(!Path::new(&staged).parent().unwrap().exists());
    assert_eq!(fs::read(&fixture.source).unwrap(), b"hello");

    fixture.prepare("");
    assert_eq!(
        fixture.bridge.request(&upload).await.unwrap(),
        json!({"uploaded": NAME})
    );
}

async fn assert_create_only_relay(fixture: &mut Fixture) {
    let stock_upload = fixture.directory.path().join("stock-upload");
    fs::remove_file(&stock_upload).unwrap();
    fixture.enable_create_only();
    fixture.prepare("");
    let review = fixture.arguments("relay-review");
    assert_eq!(
        fixture.bridge.request(&review).await.unwrap()["createOnly"],
        true
    );

    let mut upload = fixture.upload_arguments();
    upload.push("--create-only".into());
    assert_eq!(
        fixture.bridge.request(&upload).await.unwrap(),
        json!({"uploaded": NAME})
    );

    for (mode, error) in [
        ("collision", COLLISION),
        ("duplicate", COLLISION_AFTER_UPLOAD),
        ("wrong-hash", UNCERTAIN),
        ("replacement", UNCERTAIN),
        ("create-failed", UNCERTAIN),
        ("committed-before-disconnect", UNCERTAIN),
    ] {
        fixture.prepare(mode);
        assert_eq!(fixture.bridge.request(&upload).await, Err(error), "{mode}");
        assert_eq!(fs::read(&fixture.source).unwrap(), b"hello");
    }
    let check = fixture.arguments("relay-check");
    assert_eq!(
        fixture.bridge.request(&check).await.unwrap()["copyMatches"],
        1
    );
    assert!(!stock_upload.exists());
    assert_cancellation(fixture).await;

    let helper = fixture.bridge.create_helper.take();
    assert!(fixture.bridge.request(&upload).await.is_err());
    assert!(!stock_upload.exists());
    fixture.bridge.create_helper = helper;
}
