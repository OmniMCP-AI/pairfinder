use super::*;
use std::ffi::OsString;
use tokio::signal::unix::{signal, SignalKind};

const IDENTITY: &str = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const ACCOUNT_IDENTITY: &str = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
const OTHER_ACCOUNT_IDENTITY: &str =
    "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210";
const DIGEST: &str = "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824";

struct Fixture {
    directory: tempfile::TempDir,
    source: String,
    nonce: String,
    copy_name: String,
    bridge: Bridge,
}

impl Fixture {
    fn new() -> Self {
        Self::for_name("report.txt", "report.txt")
    }

    fn for_name(source_name: &str, copy_leaf: &str) -> Self {
        let directory = tempfile::tempdir().unwrap();
        let source = directory.path().join(source_name);
        let mut random = [0; 16];
        getrandom::fill(&mut random).unwrap();
        let nonce = format!("{:032x}", u128::from_be_bytes(random));
        let copy_name = format!("PairFinder-{nonce}-{copy_leaf}");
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
    case "$(cat "$mode_file")" in
    changed-write-scope) printf '%s' 'scope=drive.metadata' > "$mode_file" ;;
    changed-destination) printf '%s' rebound-folder > "$mode_file" ;;
    esac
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
    scope=*) printf 'scope = %s\n' "${{mode#scope=}}" ;;
    esac
    ;;
rc:--loopback)
    [ "$3" = config/paths ] || exit 4
    printf '{{"config":"%s/rclone.conf"}}' "$PWD"
    ;;
backend:query)
    [ "$3" = 'Team Work:' ] && [ "$4" = "'reports-id' in parents and trashed = false and name = '{copy_name}'" ] || exit 4
    touch stock-query
    case "$mode" in
    revoked) exit 1 ;;
    incomplete-search) printf '%s\n' 'ERROR : search result INCOMPLETE' >&2 ;;
    collision)
        printf '%s' '[{{"id":"existing-id","name":"{copy_name}","mimeType":"text/plain","parents":["reports-id"]}}]'
        exit 0
        ;;
    native-document)
        printf '%s' '[{{"id":"document-id","name":"{copy_name}","mimeType":"application/vnd.google-apps.document","parents":["reports-id"]}}]'
        exit 0
        ;;
    esac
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
    row=$(printf '{{"id":"%s","name":"{copy_name}","mimeType":"text/plain","parents":["%s"],"size":"5","sha256Checksum":"%s","properties":{{"pairfinder-relay-id":"%s"}}}}' "$object_id" "$parent" "$digest" "$marker")
    if [ "$mode" = incomplete-verification ]; then
        printf '%s\n' 'ERROR : search result INCOMPLETE' >&2
    fi
    if [ -f concurrent-entry ]; then
        printf '[%s,{{"id":"concurrent-id","name":"{copy_name}","mimeType":"text/plain","parents":["reports-id"]}}]' "$row"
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
    exit 1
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
            nonce,
            copy_name,
            bridge,
        }
    }

    fn install_create_only_helper(&mut self) {
        let helper = self.directory.path().join("create-only");
        let copy_name = &self.copy_name;
        fs::write(
            &helper,
            format!(
                r#"#!/bin/sh
set -eu
cd -- "$(dirname -- "$0")"
mode=$(cat mode)
account={ACCOUNT_IDENTITY}
if [ "$mode" = changed-account ]; then account={OTHER_ACCOUNT_IDENTITY}; fi
if [ "$1" = --identify ]; then
    [ "$#" = 3 ] && [ "$2" = "$PWD/rclone.conf" ] && [ "$3" = 'Team Work' ] || exit 1
    printf '%s\n' "$1" >> account-calls
    if [ "$mode" = legacy-invalid-account ]; then printf 'invalid\n'; exit 0; fi
    printf '%s\n' "$account"
    exit 0
fi
if [ "$1" = --describe-account ]; then
    [ "$#" = 3 ] && [ "$2" = "$PWD/rclone.conf" ] && [ "$3" = 'Team Work' ] || exit 1
    printf '%s\n' "$1" >> account-calls
    case "$mode" in
    legacy-account|legacy-invalid-account) exit 1 ;;
    new-account-request-failed) exit 2 ;;
    partial-account-response) printf 'invalid\n'; exit 1 ;;
    missing-account-identity) printf '{{"accountLabel":"fixture@example.invalid"}}\n'; exit 0 ;;
    malformed-account-identity) printf '{{"accountIdentity":"%064d"}}\n' 0 | tr 0 A; exit 0 ;;
    unterminated-account-identity) printf '{{"accountIdentity":"%s"' "$account"; exit 0 ;;
    oversized-account-identity) printf '%02049d\n' 0; exit 0 ;;
    missing-account-label) printf '{{"accountIdentity":"%s"}}\n' "$account"; exit 0 ;;
    malformed-account-label) printf '{{"accountIdentity":"%s","accountLabel":true}}\n' "$account"; exit 0 ;;
    multiline-account-label) printf '{{"accountIdentity":"%s","accountLabel":"Bad\\nLabel"}}\n' "$account"; exit 0 ;;
    bidi-account-label) printf '{{"accountIdentity":"%s","accountLabel":"Bad\\u202eLabel"}}\n' "$account"; exit 0 ;;
    esac
    label=first@example.invalid
    if [ "$mode" = changed-account ]; then label=second@example.invalid; fi
    printf '{{"accountIdentity":"%s","accountLabel":"%s"}}\n' "$account" "$label"
    exit 0
fi
if [ "$1" = --check-copy ]; then
    [ "$#" = 6 ] && [ "$2" = "$PWD/rclone.conf" ] && [ "$3" = 'Team Work' ] &&
        [ "$4" = reports-id ] && [ "$5" = '{copy_name}' ] || exit 1
    printf '%s' "$6" > checked-account
    [ "$6" = "$account" ] || exit 3
    case "$mode" in
    revoked|incomplete-verification) exit 1 ;;
    malformed-check) printf '{{"copyMatches":null}}\n'; exit 0 ;;
    oversized-check-count) printf '{{"copyMatches":5001}}\n'; exit 0 ;;
    failed-check-with-count) printf '{{"copyMatches":0}}\n'; exit 1 ;;
    rebound-after-check) printf '%s' rebound-folder > mode ;;
    waiting-check) printf '%s' "$$" > check-pid; exec /bin/sleep 15 ;;
    esac
    matches=0
    if [ -f uploaded ]; then matches=1; fi
    if [ -f concurrent-entry ]; then matches=2; fi
    printf '{{"copyMatches":%s}}\n' "$matches"
    exit 0
fi
[ "$#" = 7 ] && [ "$1" = "$PWD/rclone.conf" ] && [ "$2" = 'Team Work' ] && [ "$3" = reports-id ] && [ "$4" = '{copy_name}' ] || exit 1
printf '%s' "$7" > approved-account
[ "$7" = "$account" ] || exit 3
printf '%s' "$5" > upload-marker
printf '%s' "$6" > staged-path
case "$mode" in
waiting)
    printf '%s' "$$" > upload-pid
    exec /bin/sleep 15
    ;;
collision|native-document|revoked) touch invalid-write; exit 1 ;;
duplicate) printf '%s' 'another writer wrote this' > concurrent-entry ;;
interrupted) exit 1 ;;
esac
/bin/cp "$6" uploaded
if [ "$mode" = committed-before-disconnect ]; then
    printf '%s\n' '{copy_name}' >> upload-attempts
    exit 1
fi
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
        let _ = fs::remove_file(self.directory.path().join("account-calls"));
        fs::write(self.directory.path().join("mode"), mode).unwrap();
    }

    fn arguments(&self, operation: &str) -> Vec<OsString> {
        [
            operation,
            "Team Work",
            "Reports",
            "reports-id",
            &self.source,
            &self.nonce,
        ]
        .into_iter()
        .map(OsString::from)
        .collect()
    }

    fn upload_arguments(&self) -> Vec<OsString> {
        let mut args = self.arguments("relay-upload");
        args.extend([
            IDENTITY.into(),
            "5".into(),
            "--create-only".into(),
            ACCOUNT_IDENTITY.into(),
        ]);
        args
    }

    fn check_arguments(&self) -> Vec<OsString> {
        let mut args = self.arguments("relay-check");
        args.push(ACCOUNT_IDENTITY.into());
        args
    }
}

async fn assert_blocked_destination_leaves_source_untouched(fixture: &mut Fixture) {
    fixture.prepare("");
    let review = fixture.arguments("relay-review");
    assert_eq!(
        fixture.bridge.request(&review).await.unwrap()["copyName"],
        fixture.copy_name
    );
    let source_contact = format!("{}.contacted", fixture.source);
    fs::remove_file(&source_contact).unwrap();

    let upload = fixture.upload_arguments();
    for (mode, expected) in [
        ("rebound-folder", DESTINATION_CHANGED),
        ("revoked", super::super::ACCESS),
        ("incomplete-search", DRIVE_CHECK_FAILED),
        ("collision", COLLISION),
    ] {
        fixture.prepare(mode);
        assert_eq!(
            fixture.bridge.request(&upload).await,
            Err(expected),
            "{mode}"
        );
        assert!(
            !Path::new(&source_contact).exists(),
            "{mode}: source was read"
        );
        assert!(!fixture.directory.path().join("staged-path").exists());
        assert!(!fixture.directory.path().join("uploaded").exists());
    }

    // A destination change during staging must still prevent the upload.
    fixture.prepare("changed-destination");
    assert_eq!(
        fixture.bridge.request(&upload).await,
        Err(DESTINATION_CHANGED)
    );
    fs::remove_file(&source_contact).unwrap();
    assert!(!fixture.directory.path().join("staged-path").exists());
    assert!(!fixture.directory.path().join("uploaded").exists());
    assert_eq!(fs::read(&fixture.source).unwrap(), b"hello");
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
    assert_eq!(result.unwrap(), json!({"uploaded": fixture.copy_name}));
    #[cfg(target_os = "macos")]
    {
        let expected_root = env::var_os("PAIRFINDER_TEST_DARWIN_TEMP_DIR").unwrap();
        let staged = fs::read_to_string(fixture.directory.path().join("staged-path")).unwrap();
        let stage = Path::new(&staged).parent().unwrap();
        assert_eq!(
            stage.parent().unwrap().canonicalize().unwrap(),
            PathBuf::from(expected_root)
        );
        assert!(!stage.exists());
    }
}

async fn assert_long_name_is_reviewed_uploaded_and_checked() {
    let source_name = format!("résumé-{}📁.archive.jpeg", "月報".repeat(36));
    let copy_leaf = format!("résumé-{}月.jpeg", "月報".repeat(32));
    let mut fixture = Fixture::for_name(&source_name, &copy_leaf);
    fixture.install_create_only_helper();
    fixture.prepare("");

    let review = fixture.arguments("relay-review");
    let reviewed = fixture.bridge.request(&review).await.unwrap();
    assert_eq!(reviewed["copyName"], fixture.copy_name);

    let upload = fixture.upload_arguments();
    assert_eq!(
        fixture.bridge.request(&upload).await.unwrap(),
        json!({"uploaded": reviewed["copyName"]})
    );

    let check = fixture.check_arguments();
    assert_eq!(
        fixture.bridge.request(&check).await.unwrap(),
        json!({"copyName": reviewed["copyName"], "copyMatches": 1})
    );
    assert_eq!(fs::read(&fixture.source).unwrap(), b"hello");
    assert_eq!(
        fs::read(fixture.directory.path().join("uploaded")).unwrap(),
        b"hello"
    );
}

async fn assert_copy_name_boundaries() {
    let exact = format!("{}.txt", "a".repeat(207));
    let hidden = format!(".{}", "a".repeat(210));
    let extensionless = "a".repeat(208);
    for (source_name, copy_leaf) in [
        (exact.clone(), exact),
        (format!("{hidden}rest"), hidden),
        (format!("{extensionless}📁"), extensionless),
        (format!("月報.{}", "a".repeat(208)), "月報".to_owned()),
    ] {
        let mut fixture = Fixture::for_name(&source_name, &copy_leaf);
        fixture.install_create_only_helper();
        fixture.prepare("");
        let review = fixture.arguments("relay-review");
        let reviewed = fixture.bridge.request(&review).await.unwrap();
        assert_eq!(reviewed["copyName"], fixture.copy_name);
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
        format!("{}\n", fixture.copy_name)
    );

    // The NAS can still be offline when the user checks Drive.
    fs::remove_file(&fixture.source).unwrap();
    let contacted_source = format!("{}.contacted", fixture.source);
    fs::remove_file(&contacted_source).unwrap();
    let stock_query = fixture.directory.path().join("stock-query");
    fs::remove_file(&stock_query).unwrap();
    let check = fixture.check_arguments();
    assert_eq!(
        fixture.bridge.request(&check).await.unwrap(),
        json!({"copyName": fixture.copy_name, "copyMatches": 1})
    );
    assert_eq!(
        fs::read_to_string(fixture.directory.path().join("checked-account")).unwrap(),
        ACCOUNT_IDENTITY
    );
    assert_eq!(
        fs::read(fixture.directory.path().join("uploaded")).unwrap(),
        b"hello"
    );

    fs::write(fixture.directory.path().join("concurrent-entry"), b"race").unwrap();
    assert_eq!(
        fixture.bridge.request(&check).await.unwrap(),
        json!({"copyName": fixture.copy_name, "copyMatches": 2})
    );

    for (mode, error) in [
        ("changed-account", CHECK_ACCOUNT_CHANGED),
        ("revoked", DRIVE_CHECK_FAILED),
        ("rebound-folder", DESTINATION_CHANGED),
        ("rebound-after-check", DESTINATION_CHANGED),
        ("incomplete-folder", DRIVE_CHECK_FAILED),
        ("incomplete-verification", DRIVE_CHECK_FAILED),
        ("malformed-check", DRIVE_CHECK_FAILED),
        ("oversized-check-count", DRIVE_CHECK_FAILED),
        ("failed-check-with-count", DRIVE_CHECK_FAILED),
    ] {
        fs::write(fixture.directory.path().join("mode"), mode).unwrap();
        assert_eq!(fixture.bridge.request(&check).await, Err(error), "{mode}");
    }
    let mut unreviewed = check.clone();
    *unreviewed.last_mut().unwrap() = "invalid account".into();
    assert_eq!(
        fixture.bridge.request(&unreviewed).await,
        Err(CHECK_REVIEW_REQUIRED)
    );

    fixture.prepare("waiting-check");
    let pid_file = fixture.directory.path().join("check-pid");
    let send_cancellation = async {
        loop {
            if let Some(pid) = fs::read_to_string(&pid_file)
                .ok()
                .and_then(|pid| pid.parse::<i32>().ok())
            {
                assert_eq!(unsafe { libc::raise(libc::SIGTERM) }, 0);
                break pid;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    };
    let (result, check_pid) = tokio::time::timeout(Duration::from_secs(5), async {
        tokio::join!(fixture.bridge.request(&check), send_cancellation)
    })
    .await
    .unwrap();
    assert_eq!(result, Err(CANCELLED));
    assert_eq!(unsafe { libc::kill(check_pid, 0) }, -1);

    fixture.prepare("");
    assert_eq!(
        fixture.bridge.request(&check).await.unwrap(),
        json!({"copyName": fixture.copy_name, "copyMatches": 0})
    );
    assert!(!fixture.directory.path().join("uploaded").exists());
    assert!(!stock_query.exists());
    assert!(!Path::new(&contacted_source).exists());
    assert_eq!(
        fs::read_to_string(fixture.directory.path().join("upload-attempts")).unwrap(),
        format!("{}\n", fixture.copy_name)
    );
    fs::write(&fixture.source, b"hello").unwrap();
}

async fn assert_relay_write_requires_a_create_scope(fixture: &mut Fixture) {
    let destination =
        ["relay-destination", "Team Work", "Reports", "reports-id"].map(OsString::from);
    let review = fixture.arguments("relay-review");
    let upload = fixture.upload_arguments();
    let browse = ["relay-list", "Team Work", ""].map(OsString::from);
    let check = fixture.check_arguments();
    let source_contact = format!("{}.contacted", fixture.source);
    let explanation = "This Google Drive remote has no configured OAuth scope for creating files. Choose a remote configured for uploads.";
    for mode in [
        "scope=drive.metadata",
        "scope=drive.readonly, drive.metadata",
        "scope=drive.readonly, drive.metadata.readonly",
    ] {
        fixture.prepare(mode);
        for args in [&destination[..], &review, &upload] {
            assert_eq!(
                fixture.bridge.request(args).await,
                Err(explanation),
                "{mode}"
            );
        }

        let listing = fixture.bridge.request(&browse).await.unwrap();
        assert_eq!(listing["entries"][0]["id"], "reports-id");
        assert_eq!(
            fixture.bridge.request(&check).await.unwrap(),
            json!({"copyName": fixture.copy_name, "copyMatches": 0})
        );
        assert!(!Path::new(&source_contact).exists());
        assert!(!fixture.directory.path().join("staged-path").exists());
        assert!(!fixture.directory.path().join("uploaded").exists());
    }

    for mode in [
        "",
        "scope=",
        "scope=drive",
        "scope=drive.readonly, drive.file",
        "scope=drive.appdata",
        "scope=drive.appfolder",
    ] {
        fixture.prepare(mode);
        assert_eq!(
            fixture.bridge.request(&destination).await.unwrap(),
            json!({"destinationID": "reports-id"}),
            "{mode}"
        );
    }

    fixture.prepare("changed-write-scope");
    assert_eq!(fixture.bridge.request(&upload).await, Err(explanation));
    assert!(Path::new(&source_contact).exists());
    assert!(!fixture.directory.path().join("staged-path").exists());
    assert!(!fixture.directory.path().join("uploaded").exists());
    assert_eq!(fs::read(&fixture.source).unwrap(), b"hello");
}

#[tokio::test]
async fn verifies_a_reviewed_relay_and_reports_uncertain_outcomes() {
    #[cfg(target_os = "macos")]
    if env::var_os("PAIRFINDER_TEST_DARWIN_TEMP_DIR").is_none() {
        // Exercise a real inherited TMPDIR without changing the test runner's environment.
        let inherited_temp = tempfile::tempdir_in("/private/tmp").unwrap();
        let output = std::process::Command::new("/usr/bin/getconf")
            .arg("DARWIN_USER_TEMP_DIR")
            .output()
            .unwrap();
        assert!(output.status.success());
        let system_temp = Path::new(std::str::from_utf8(&output.stdout).unwrap().trim_end())
            .canonicalize()
            .unwrap();
        let output = std::process::Command::new(env::current_exe().unwrap())
            .args([
                "--exact",
                "cloud_browser::relay::tests::verifies_a_reviewed_relay_and_reports_uncertain_outcomes",
            ])
            .env("TMPDIR", inherited_temp.path())
            .env("PAIRFINDER_TEST_DARWIN_TEMP_DIR", system_temp)
            .output()
            .unwrap();
        let stdout = String::from_utf8_lossy(&output.stdout);
        assert!(
            output.status.success() && stdout.contains("running 1 test"),
            "{stdout}\n{}",
            String::from_utf8_lossy(&output.stderr)
        );
        return;
    }
    // Cancellation sends a process-wide signal. Run the relay cases together
    // so it cannot interrupt another fixture's command.
    let mut fixture = Fixture::new();
    assert_missing_helper_stops_before_staging(&mut fixture).await;
    fixture.install_create_only_helper();
    assert_review_binds_the_account_before_upload(&mut fixture).await;
    assert_blocked_destination_leaves_source_untouched(&mut fixture).await;
    assert_relay_write_requires_a_create_scope(&mut fixture).await;
    assert_upload_uses_reviewed_folder(&mut fixture).await;
    assert_long_name_is_reviewed_uploaded_and_checked().await;
    assert_copy_name_boundaries().await;
    assert_interrupted_copy_name_can_be_checked_without_the_source(&mut fixture).await;
    fixture.prepare("");
    let review = fixture.arguments("relay-review");
    assert_eq!(
        fixture.bridge.request(&review).await.unwrap(),
        json!({"copyName":fixture.copy_name,"size":5,"maxUpload":536870912,"sourceIdentity":IDENTITY,"createOnly":true,"accountIdentity":ACCOUNT_IDENTITY,"accountLabel":"first@example.invalid"})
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
        json!({"uploaded": fixture.copy_name})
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
            "duplicate" => {
                assert_eq!(error, COLLISION_AFTER_UPLOAD);
                assert_eq!(
                    fs::read(fixture.directory.path().join("concurrent-entry")).unwrap(),
                    b"another writer wrote this"
                );
                assert_eq!(
                    fs::read(fixture.directory.path().join("uploaded")).unwrap(),
                    b"hello"
                );
            }
            "revoked" => assert!(error.contains("access")),
            _ => assert!(error.contains("could not be confirmed")),
        }
        assert_eq!(fs::read(&fixture.source).unwrap(), b"hello");
        assert!(!fixture.directory.path().join("invalid-write").exists());
    }
    let staged = fs::read_to_string(fixture.directory.path().join("staged-path")).unwrap();
    assert!(!Path::new(&staged).parent().unwrap().exists());

    assert_cancellation(&mut fixture).await;
    assert!(!fixture.directory.path().join("stock-upload").exists());
}

async fn assert_review_binds_the_account_before_upload(fixture: &mut Fixture) {
    let review = fixture.arguments("relay-review");
    let approved_account = fixture.directory.path().join("approved-account");
    let calls = fixture.directory.path().join("account-calls");
    let uploaded = fixture.directory.path().join("uploaded");
    fixture.prepare("");
    let reply = fixture.bridge.request(&review).await.unwrap();
    assert_eq!(reply["accountIdentity"], ACCOUNT_IDENTITY);
    assert_eq!(reply["accountLabel"], "first@example.invalid");
    assert_eq!(fs::read_to_string(&calls).unwrap(), "--describe-account\n");
    assert!(!approved_account.exists());
    assert!(!uploaded.exists());

    fixture.prepare("changed-account");
    let other = fixture.bridge.request(&review).await.unwrap();
    assert_eq!(other["accountIdentity"], OTHER_ACCOUNT_IDENTITY);
    assert_eq!(other["accountLabel"], "second@example.invalid");

    for mode in [
        "missing-account-label",
        "malformed-account-label",
        "multiline-account-label",
        "bidi-account-label",
    ] {
        fixture.prepare(mode);
        let unlabeled = fixture.bridge.request(&review).await.unwrap();
        assert_eq!(unlabeled["accountIdentity"], ACCOUNT_IDENTITY, "{mode}");
        assert!(unlabeled["accountLabel"].is_null(), "{mode}");
        assert_eq!(fs::read_to_string(&calls).unwrap(), "--describe-account\n");
    }

    fixture.prepare("legacy-account");
    let legacy = fixture.bridge.request(&review).await.unwrap();
    assert_eq!(legacy["accountIdentity"], ACCOUNT_IDENTITY);
    assert!(legacy["accountLabel"].is_null());
    assert_eq!(
        fs::read_to_string(&calls).unwrap(),
        "--describe-account\n--identify\n"
    );

    for mode in [
        "missing-account-identity",
        "malformed-account-identity",
        "unterminated-account-identity",
        "oversized-account-identity",
        "partial-account-response",
        "new-account-request-failed",
        "legacy-invalid-account",
    ] {
        fixture.prepare(mode);
        let error = fixture.bridge.request(&review).await.unwrap_err();
        assert!(
            error.contains("couldn’t verify the Google Drive account"),
            "{mode}: {error}"
        );
        let expected_calls = if mode == "legacy-invalid-account" {
            "--describe-account\n--identify\n"
        } else {
            "--describe-account\n"
        };
        assert_eq!(
            fs::read_to_string(&calls).unwrap(),
            expected_calls,
            "{mode}"
        );
    }

    fixture.prepare("");
    let source_contact = format!("{}.contacted", fixture.source);
    fs::remove_file(&source_contact).unwrap();
    let mut upload = fixture.upload_arguments();
    upload.pop();
    for identity in [None, Some(ACCOUNT_IDENTITY.to_ascii_uppercase())] {
        let mut request = upload.clone();
        request.extend(identity.map(OsString::from));
        let error = fixture.bridge.request(&request).await.unwrap_err();
        assert!(error.contains("Review the SMB file again"), "{error}");
        assert!(!Path::new(&source_contact).exists());
        assert!(!approved_account.exists());
        assert!(!uploaded.exists());
    }

    let identity = reply["accountIdentity"].as_str().unwrap();
    upload.push(identity.into());
    fixture.prepare("changed-account");
    let error = fixture.bridge.request(&upload).await.unwrap_err();
    assert!(
        error.contains("account changed") && error.contains("Reopen this review"),
        "{error}"
    );
    assert_eq!(fs::read_to_string(&approved_account).unwrap(), identity);
    assert!(!uploaded.exists());
    assert!(!relay_stage_root()
        .unwrap()
        .join(format!(".pairfinder-relay-{}", fixture.nonce))
        .exists());
    assert_eq!(fs::read(&fixture.source).unwrap(), b"hello");
    fs::remove_file(&approved_account).unwrap();
}

async fn assert_cancellation(fixture: &mut Fixture) {
    let upload = fixture.upload_arguments();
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
        json!({"uploaded": fixture.copy_name})
    );
}

async fn assert_missing_helper_stops_before_staging(fixture: &mut Fixture) {
    fixture.prepare("");
    let review = fixture.arguments("relay-review");
    let upload = fixture.upload_arguments();
    // With the stage already reserved, a staging attempt would report STAGE_EXISTS.
    let reserved = tempfile::Builder::new()
        .prefix(&format!(".pairfinder-relay-{}", fixture.nonce))
        .rand_bytes(0)
        .tempdir_in(relay_stage_root().unwrap())
        .unwrap();
    for args in [&review, &upload] {
        assert_eq!(
            fixture.bridge.request(args).await,
            Err(CREATE_HELPER_UNAVAILABLE)
        );
    }
    reserved.close().unwrap();
    assert!(!Path::new(&format!("{}.contacted", fixture.source)).exists());
    assert!(!fixture.directory.path().join("stock-upload").exists());
    let legacy_check = fixture.arguments("relay-check");
    assert_eq!(
        fixture.bridge.request(&legacy_check).await,
        Err(CHECK_REVIEW_REQUIRED)
    );
    assert_eq!(
        fixture.bridge.request(&fixture.check_arguments()).await,
        Err(CREATE_HELPER_UNAVAILABLE)
    );
}
