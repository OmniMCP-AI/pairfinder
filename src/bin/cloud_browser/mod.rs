mod relay;

use crate::download_stage::{LocalStage, DIRECTORY_FLAGS};
use crate::local_destination::mutable_path;
use rustix::fs::{fstat, open, statat, AtFlags, Mode};
use rustix::io::Errno;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet};
use std::env;
use std::ffi::{OsStr, OsString};
use std::fs;
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::process::{ExitStatus, Stdio};
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::process::Command;
use tokio::signal::unix::{signal, Signal, SignalKind};
use tokio::time::timeout;

const MAX_METADATA: u64 = 2 * 1024 * 1024;
const MAX_PREVIEW_SAMPLE: usize = 32 * 1024;
const MAX_PREVIEW_FILE: u64 = 8 * 1024 * 1024;
const MAX_DOWNLOAD: u64 = 512 * 1024 * 1024;
const MAX_ENTRIES: usize = 5_000;
const MAX_LEAF_BYTES: usize = 255;
const ACCESS: &str =
    "Google Drive is unavailable. Check your connection and this account’s access in rclone.";
const INVALID_RESPONSE: &str = "rclone returned unreadable Google Drive metadata.";
const INCOMPLETE_LIST: &str = "Google Drive did not return a complete folder listing. Check this account’s access and try again.";
const FOLDER_CHANGED: &str =
    "The selected Google Drive folder changed or is unavailable. Browse its parent and select it again.";
const SOURCE_CHANGED: &str =
    "The selected file changed or is unavailable. Refresh the folder and select it again.";
const TEXT_ONLY: &str = "Preview is available for UTF-8 text files.";
const PREVIEW_TOO_LARGE: &str =
    "Preview can verify text files up to 8 MiB. Use Download to open a larger file.";
const METADATA_ONLY: &str = "This Google Drive remote has metadata-only access. To preview or download files, configure and reconnect it in rclone with the drive.readonly scope.";
const DESTINATION: &str = "The selected local folder is unavailable or protected.";
const DOWNLOAD_FOLDER_CHANGED: &str =
    "The selected local folder changed. Choose it again to review the download.";
const CANCELLED: &str = "Cancelled.";

#[derive(Deserialize)]
#[serde(rename_all = "PascalCase")]
struct DriveRow {
    name: String,
    #[serde(default, rename = "ID")]
    id: String,
    is_dir: bool,
    #[serde(default)]
    mime_type: String,
    size: i64,
    #[serde(default)]
    hashes: BTreeMap<String, String>,
}

#[derive(Deserialize)]
struct ConfiguredRemote {
    name: String,
    #[serde(rename = "type")]
    backend: String,
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
enum DriveLocation {
    MyDrive,
    SharedDrive,
    SharedDriveFolder,
    ConfiguredFolder,
    SharedWithMe,
}

struct DriveConfig {
    location: DriveLocation,
    has_create_scope: bool,
    metadata_only: bool,
}

impl DriveConfig {
    const SCOPE_SETTINGS: [(&'static str, &'static str); 5] = [
        ("type", "TYPE"),
        ("team_drive", "TEAM_DRIVE"),
        ("root_folder_id", "ROOT_FOLDER_ID"),
        ("shared_with_me", "SHARED_WITH_ME"),
        ("scope", "SCOPE"),
    ];

    fn from_redacted_config(remote: &str, config: &str, relay: bool) -> Option<Self> {
        let mut lines = config.lines();
        if lines.next()? != format!("[{remote}]") {
            return None;
        }
        let mut options = BTreeMap::new();
        for line in lines {
            if line.starts_with('[') {
                return None;
            }
            if let Some((key, value)) = line.split_once(" = ") {
                if Self::SCOPE_SETTINGS
                    .iter()
                    .any(|&(option, _)| option == key)
                    && options.insert(key, value.trim()).is_some()
                {
                    return None;
                }
            }
        }
        let overrides = if relay {
            BTreeMap::new()
        } else {
            Self::scope_overrides(remote)?
        };
        let setting = |key| {
            overrides
                .get(key)
                .map(String::as_str)
                .or_else(|| options.get(key).copied())
                .unwrap_or_default()
        };
        if setting("type") != "drive" {
            return None;
        }
        let shared_with_me = match (relay, setting("shared_with_me")) {
            (true, _) | (false, "" | "0" | "f" | "F" | "false" | "False" | "FALSE") => false,
            (false, "1" | "t" | "T" | "true" | "True" | "TRUE") => true,
            _ => return None,
        };
        let scope = setting("scope");
        let mut scopes = scope.split(',').map(str::trim);
        let app_folder = scopes.clone().any(|scope| scope == "drive.appfolder");
        let metadata_only = scopes
            .clone()
            .all(|scope| matches!(scope, "drive.metadata" | "drive.metadata.readonly"));
        // rclone defaults to drive when no scope is configured.
        let has_create_scope = scope.is_empty()
            || scopes.any(|scope| {
                matches!(
                    scope,
                    "drive" | "drive.file" | "drive.appdata" | "drive.appfolder"
                )
            });
        let location = match (
            shared_with_me,
            !setting("team_drive").is_empty(),
            !setting("root_folder_id").is_empty() || app_folder,
        ) {
            (true, _, _) => DriveLocation::SharedWithMe,
            (false, true, true) => DriveLocation::SharedDriveFolder,
            (false, true, false) => DriveLocation::SharedDrive,
            (false, false, true) => DriveLocation::ConfiguredFolder,
            (false, false, false) => DriveLocation::MyDrive,
        };
        Some(Self {
            location,
            has_create_scope,
            metadata_only,
        })
    }

    fn scope_overrides(remote: &str) -> Option<BTreeMap<&'static str, String>> {
        // rclone uppercases the section name without changing spaces or punctuation.
        let uppercase = remote.to_uppercase();
        if uppercase.chars().count() != remote.chars().count() {
            // Go uses single-character casing. Don't guess an environment key when Rust expands one.
            return (!env::vars_os().any(|(name, _)| {
                name.to_str().is_some_and(|name| {
                    name.starts_with("RCLONE_CONFIG_")
                        && Self::SCOPE_SETTINGS.iter().any(|&(_, key)| {
                            name.strip_suffix(key)
                                .is_some_and(|prefix| prefix.ends_with('_'))
                        })
                })
            }))
            .then(BTreeMap::new);
        }
        let mut overrides = BTreeMap::new();
        for (setting, key) in Self::SCOPE_SETTINGS {
            if let Some(value) = env::var_os(format!("RCLONE_CONFIG_{uppercase}_{key}")) {
                overrides.insert(setting, value.into_string().ok()?);
            }
        }
        Some(overrides)
    }
}

#[derive(Serialize)]
struct Entry {
    name: String,
    id: String,
    directory: bool,
    size: Option<u64>,
    sha256: Option<String>,
    text: bool,
}

struct Selection<'a> {
    remote: &'a str,
    folder: &'a str,
    folder_id: Option<&'a str>,
    name: &'a str,
    id: &'a str,
    sha256: &'a str,
}

impl Selection<'_> {
    fn target(&self) -> String {
        format!("{}:{}", self.remote, self.folder)
    }
}

struct Bridge {
    executable: PathBuf,
    create_helper: Option<PathBuf>,
    #[cfg(test)]
    source_fixture: Option<PathBuf>,
    terminate: Signal,
    interrupt: Signal,
}

#[tokio::main(flavor = "current_thread")]
pub(super) async fn run() {
    let args: Vec<_> = env::args_os().skip(1).collect();
    if args.first().is_some_and(|arg| arg == "__relay-source") {
        if !relay::source_main(&args) {
            std::process::exit(1);
        }
        return;
    }
    let result = match Bridge::new() {
        Ok(mut bridge) => bridge.request(&args).await,
        Err(error) => Err(error),
    };
    let reply = match result {
        Ok(reply) => reply,
        Err(CANCELLED) => return,
        Err(error) => json!({"error": error}),
    };
    let _ = serde_json::to_writer(io::stdout().lock(), &reply);
}

impl Bridge {
    fn new() -> Result<Self, &'static str> {
        let executable = env::var_os("PAIRFINDER_RCLONE")
            .map(PathBuf::from)
            .or_else(|| {
                let path = env::var_os("PATH").unwrap_or_default();
                env::split_paths(&path)
                    .chain([
                        PathBuf::from("/opt/homebrew/bin"),
                        PathBuf::from("/usr/local/bin"),
                    ])
                    .filter(|path| path.is_absolute())
                    .map(|path| path.join("rclone"))
                    .find(|path| path.is_file())
            })
            .filter(|path| path.is_absolute())
            .ok_or("rclone was not found. Configure an installed rclone to browse Google Drive.")?;
        Ok(Self {
            executable,
            create_helper: env::var_os("PAIRFINDER_DRIVE_CREATE")
                .map(PathBuf::from)
                .or_else(|| {
                    env::current_exe()
                        .ok()
                        .map(|path| path.with_file_name("pairfinder-drive-create"))
                }),
            #[cfg(test)]
            source_fixture: None,
            terminate: signal(SignalKind::terminate())
                .map_err(|_| "Can’t monitor cancellation.")?,
            interrupt: signal(SignalKind::interrupt())
                .map_err(|_| "Can’t monitor cancellation.")?,
        })
    }

    async fn request(&mut self, args: &[OsString]) -> Result<Value, &'static str> {
        if args == ["accounts"] {
            return Ok(json!({"accounts": self.accounts(false).await?}));
        }
        if args == ["relay-accounts"] {
            return Ok(json!({"accounts": self.accounts(true).await?}));
        }
        let [operation, remote, folder, extra @ ..] = args else {
            return Err("Choose a Google Drive account and folder.");
        };
        let remote = remote
            .to_str()
            .filter(|name| valid_remote(name))
            .ok_or("Choose a configured Google Drive remote.")?;
        let folder = folder
            .to_str()
            .filter(|path| valid_folder(path))
            .ok_or("Enter a relative Google Drive folder path.")?;
        let operation = operation.to_str();
        let relay = matches!(
            operation,
            Some(
                "relay-list"
                    | "relay-destination"
                    | "relay-review"
                    | "relay-upload"
                    | "relay-check"
            )
        );
        self.check_account(remote, relay).await?;
        if matches!(
            operation,
            Some("relay-destination" | "relay-review" | "relay-upload")
        ) {
            self.check_relay_write_scope(remote).await?;
        }
        match (operation, extra) {
            (Some("list"), [] | [_]) => {
                let expected = expected_folder_id(extra.first())?;
                // Check the selection around the path-based read in the same configured Drive view.
                if let Some(id) = expected {
                    self.check_selected_folder(remote, folder, id).await?;
                }
                let entries = self.list(&format!("{remote}:{folder}")).await?;
                if let Some(id) = expected {
                    self.check_selected_folder(remote, folder, id).await?;
                }
                let config = self.drive_config(remote, false).await?;
                let metadata_only = config.as_ref().is_some_and(|config| config.metadata_only);
                let location = config.map(|config| config.location);
                let mut reply = json!({"entries": entries, "remote": remote, "folder": folder, "location": location});
                if let Some(id) = expected {
                    reply["folderID"] = json!(id);
                }
                if metadata_only {
                    reply["metadataOnly"] = json!(true);
                }
                Ok(reply)
            }
            (Some("relay-list"), [] | [_]) => {
                let expected = extra.first().map(|id| relay_arg(id)).transpose()?;
                self.relay_list(remote, folder, expected).await
            }
            (Some("preview"), [name, id, sha256, expected @ ..]) if expected.len() <= 1 => {
                let selection = selection(remote, folder, expected.first(), name, id, sha256)?;
                self.check_content_scope(remote).await?;
                let reply = match self.preview(&selection).await {
                    Ok(reply) => reply,
                    Err(error @ (TEXT_ONLY | PREVIEW_TOO_LARGE)) => {
                        json!({"error": error, "previewUnavailable": true})
                    }
                    Err(error) => return Err(error),
                };
                self.check_content_scope(remote).await?;
                Ok(reply)
            }
            (Some("download"), [name, id, sha256, destination, protected @ ..]) => {
                let selection = selection(remote, folder, None, name, id, sha256)?;
                self.check_content_scope(remote).await?;
                self.download(&selection, Path::new(destination), protected, None)
                    .await
            }
            (
                Some("download-reviewed" | "download-reviewed-in-folder"),
                [name, id, sha256, destination, identity, options @ ..],
            ) => {
                let (folder_id, protected) = if operation == Some("download-reviewed-in-folder") {
                    let [folder_id, protected @ ..] = options else {
                        return Err(FOLDER_CHANGED);
                    };
                    (Some(folder_id), protected)
                } else {
                    (None, options)
                };
                let selection = selection(remote, folder, folder_id, name, id, sha256)?;
                self.check_content_scope(remote).await?;
                self.download(
                    &selection,
                    Path::new(destination),
                    protected,
                    Some(identity),
                )
                .await
            }
            (Some("relay-destination"), [expected]) => {
                let id = self
                    .relay_destination(remote, folder, Some(relay_arg(expected)?))
                    .await?;
                Ok(json!({"destinationID": id}))
            }
            (Some("relay-review"), [id, source, nonce]) => {
                self.relay_review(
                    remote,
                    folder,
                    relay_arg(id)?,
                    relay_arg(source)?,
                    relay_arg(nonce)?,
                )
                .await
            }
            (
                Some("relay-upload"),
                [id, source, nonce, identity, size, reviewed, account_identity],
            ) if reviewed == "--create-only" => {
                let size = relay_arg(size)?
                    .parse()
                    .map_err(|_| relay::REVIEW_REQUIRED)?;
                self.relay_upload(
                    remote,
                    folder,
                    relay_arg(id)?,
                    relay_arg(source)?,
                    relay_arg(nonce)?,
                    relay::UploadApproval {
                        source_identity: relay_arg(identity)?,
                        account_identity: account_identity
                            .to_str()
                            .ok_or(relay::REVIEW_REQUIRED)?,
                        size,
                    },
                )
                .await
            }
            (Some("relay-upload"), _) => Err(relay::REVIEW_REQUIRED),
            (Some("relay-check"), [id, source, nonce, account_identity]) => {
                self.relay_check(
                    remote,
                    folder,
                    relay_arg(id)?,
                    relay_arg(source)?,
                    relay_arg(nonce)?,
                    account_identity
                        .to_str()
                        .ok_or(relay::CHECK_REVIEW_REQUIRED)?,
                )
                .await
            }
            (Some("relay-check"), _) => Err(relay::CHECK_REVIEW_REQUIRED),
            _ => Err("Choose a valid Google Drive browser operation."),
        }
    }

    async fn check_account(&mut self, remote: &str, relay: bool) -> Result<(), &'static str> {
        let remotes = self.configured_remotes(relay).await?;
        if !remotes
            .iter()
            .any(|candidate| candidate.backend == "drive" && candidate.name == remote)
        {
            return Err("The selected Google Drive remote is no longer configured in rclone.");
        }
        if !relay {
            let namespace: String = remote.chars().map(simple_uppercase).collect();
            let shared_namespace = remotes.iter().any(|candidate| {
                candidate.name != remote
                    && candidate
                        .name
                        .chars()
                        .map(simple_uppercase)
                        .eq(namespace.chars())
            });
            if shared_namespace && has_remote_env_override(&namespace) {
                return Err("This Google Drive remote shares an rclone environment override with another remote. Rename one remote or move the override into the intended remote’s rclone configuration and unset the environment variable.");
            }
        }
        Ok(())
    }

    async fn check_content_scope(&mut self, remote: &str) -> Result<(), &'static str> {
        if self
            .drive_config(remote, false)
            .await?
            .is_some_and(|config| config.metadata_only)
        {
            return Err(METADATA_ONLY);
        }
        Ok(())
    }

    async fn drive_config(
        &mut self,
        remote: &str,
        relay: bool,
    ) -> Result<Option<DriveConfig>, &'static str> {
        let args = ["config", "redacted", remote];
        let command = if relay {
            self.relay_command(&args)
        } else {
            self.rclone_command(&args)
        };
        let mut config = Vec::new();
        match self
            .read_command(
                command,
                None,
                16 * 1024,
                &mut config,
                Duration::from_secs(2),
            )
            .await
        {
            Ok(_) => Ok(std::str::from_utf8(&config)
                .ok()
                .and_then(|text| DriveConfig::from_redacted_config(remote, text, relay))),
            Err(CANCELLED) => Err(CANCELLED),
            Err(_) => Ok(None),
        }
    }

    async fn accounts(&mut self, relay: bool) -> Result<BTreeSet<String>, &'static str> {
        Ok(self
            .configured_remotes(relay)
            .await?
            .into_iter()
            .filter(|remote| remote.backend == "drive" && valid_remote(&remote.name))
            .map(|remote| remote.name)
            .collect())
    }

    async fn configured_remotes(
        &mut self,
        relay: bool,
    ) -> Result<Vec<ConfiguredRemote>, &'static str> {
        let mut bytes = Vec::new();
        let args = &["listremotes", "--json"];
        let command = if relay {
            self.relay_command(args)
        } else {
            self.rclone_command(args)
        };
        self.read_command(command, None, MAX_METADATA, &mut bytes, Duration::from_secs(8))
            .await
            .map_err(|error| {
                if error == ACCESS {
                    "Can’t read configured remotes. Check your rclone setup and update rclone if needed."
                } else {
                    error
                }
            })?;
        serde_json::from_slice(&bytes).map_err(|_| INVALID_RESPONSE)
    }

    async fn list(&mut self, target: &str) -> Result<Vec<Entry>, &'static str> {
        let mut bytes = Vec::new();
        let args = &[
            "lsjson",
            target,
            "--max-depth",
            "1",
            "--recursive=false",
            "--hash-type",
            "sha256",
            "--drive-skip-shortcuts",
            "--drive-skip-gdocs",
            "--fast-list=false",
        ];
        let command = self.rclone_command(args);
        self.read_drive_check(command, &mut bytes, INCOMPLETE_LIST)
            .await?;
        let rows: Vec<DriveRow> = serde_json::from_slice(&bytes).map_err(|_| INVALID_RESPONSE)?;
        listed_entries(rows)
    }

    async fn check_selected_folder(
        &mut self,
        remote: &str,
        folder: &str,
        id: &str,
    ) -> Result<(), &'static str> {
        let (parent, name) = folder.rsplit_once('/').unwrap_or(("", folder));
        if name.is_empty() {
            return Err(FOLDER_CHANGED);
        }
        // list discards ambiguous names before returning entries.
        let entries = self.list(&format!("{remote}:{parent}")).await?;
        if entries
            .iter()
            .any(|entry| entry.directory && entry.name == name && entry.id == id)
        {
            Ok(())
        } else {
            Err(FOLDER_CHANGED)
        }
    }

    async fn reviewed_entry(&mut self, selection: &Selection<'_>) -> Result<Entry, &'static str> {
        let result = self.list(&selection.target()).await;
        if matches!(result, Err(CANCELLED)) {
            return Err(CANCELLED);
        }
        // A path can resolve to a different folder even if it still lists the reviewed file.
        self.check_source_folder(selection).await?;
        result?
            .into_iter()
            .find(|entry| {
                !entry.directory
                    && entry.name == selection.name
                    && entry.id == selection.id
                    && entry.sha256.as_deref() == Some(selection.sha256)
            })
            .ok_or(SOURCE_CHANGED)
    }

    async fn check_source_folder(&mut self, selection: &Selection<'_>) -> Result<(), &'static str> {
        if let Some(id) = selection.folder_id {
            self.check_selected_folder(selection.remote, selection.folder, id)
                .await?;
        }
        Ok(())
    }

    async fn preview(&mut self, selection: &Selection<'_>) -> Result<Value, &'static str> {
        self.check_source_folder(selection).await?;
        let entry = self.reviewed_entry(selection).await?;
        if !entry.text {
            return Err(TEXT_ONLY);
        }
        let size = entry.size.ok_or(SOURCE_CHANGED)?;
        if size > MAX_PREVIEW_FILE {
            return Err(PREVIEW_TOO_LARGE);
        }
        let mut bytes = Vec::new();
        self.contents(selection, size, &mut bytes, Duration::from_secs(30))
            .await?;
        if bytes.len() as u64 != size || checksum(&bytes) != selection.sha256 {
            return Err(SOURCE_CHANGED);
        }
        // Verify the source again before returning either the preview or a file-level refusal.
        self.reviewed_entry(selection).await?;
        let text = std::str::from_utf8(&bytes).map_err(|_| TEXT_ONLY)?;
        if bytes.contains(&0) {
            return Err(TEXT_ONLY);
        }
        let mut end = text.len().min(MAX_PREVIEW_SAMPLE);
        while !text.is_char_boundary(end) {
            end -= 1;
        }
        Ok(json!({"preview": &text[..end], "truncated": end < text.len()}))
    }

    async fn download(
        &mut self,
        selection: &Selection<'_>,
        folder: &Path,
        protected: &[OsString],
        reviewed_folder: Option<&OsStr>,
    ) -> Result<Value, &'static str> {
        let unavailable = if reviewed_folder.is_some() {
            DOWNLOAD_FOLDER_CHANGED
        } else {
            DESTINATION
        };
        if !folder.is_absolute() {
            return Err(DESTINATION);
        }
        let requested = folder.join(selection.name);
        let destination = mutable_path(&requested).map_err(|error| {
            if reviewed_folder.is_some() && error.kind() == io::ErrorKind::NotFound {
                DOWNLOAD_FOLDER_CHANGED
            } else {
                DESTINATION
            }
        })?;
        protect_destination(&requested, &destination, protected)?;
        let folder = destination.parent().ok_or(DESTINATION)?;
        let parent = open(folder, DIRECTORY_FLAGS, Mode::empty()).map_err(|_| unavailable)?;
        let original = fstat(&parent).map_err(|_| unavailable)?;
        if reviewed_folder
            .is_some_and(|reviewed| reviewed != OsStr::new(&download_folder_identity(&original)))
        {
            return Err(DOWNLOAD_FOLDER_CHANGED);
        }
        let check_selected_folder = || {
            if mutable_path(&requested).map_err(|_| unavailable)? != destination {
                return Err(unavailable);
            }
            let current = open(folder, DIRECTORY_FLAGS, Mode::empty())
                .and_then(|current| fstat(&current))
                .map_err(|_| unavailable)?;
            if (original.st_dev, original.st_ino) != (current.st_dev, current.st_ino) {
                return Err(unavailable);
            }
            Ok(())
        };
        let name = OsStr::new(selection.name);
        match statat(&parent, name, AtFlags::SYMLINK_NOFOLLOW) {
            Ok(_) => return Err("A file with this name already exists in the local folder."),
            Err(Errno::NOENT) => {}
            Err(_) => return Err(DESTINATION),
        }
        self.check_source_folder(selection).await?;
        let size = self
            .reviewed_entry(selection)
            .await?
            .size
            .ok_or(SOURCE_CHANGED)?;
        if size > MAX_DOWNLOAD {
            return Err("PairFinder can download Google Drive files up to 512 MiB.");
        }
        check_selected_folder()?;
        let stage = LocalStage::create(&parent, ".pairfinder-cloud-").map_err(|_| DESTINATION)?;
        let mut file = stage.create_file().map_err(|_| DESTINATION)?;
        let mut stream = VerifiedWriter {
            file: &mut file,
            digest: Sha256::new(),
        };
        let count = self
            .contents(selection, size, &mut stream, Duration::from_secs(300))
            .await?;
        if count != size || format!("{:x}", stream.digest.finalize()) != selection.sha256 {
            return Err("The downloaded content did not match Google Drive’s size and SHA-256.");
        }
        file.sync_all().map_err(|_| DESTINATION)?;
        self.reviewed_entry(selection).await?;
        check_selected_folder()?;
        match stage.publish(name) {
            Ok(()) => {}
            Err(Errno::EXIST) => {
                return Err("A file with this name already exists in the local folder.")
            }
            Err(_) => return Err("Can’t publish the download without replacing an existing file."),
        }
        Ok(json!({"downloaded": destination.to_string_lossy()}))
    }

    async fn contents(
        &mut self,
        selection: &Selection<'_>,
        limit: u64,
        destination: &mut impl Write,
        duration: Duration,
    ) -> Result<u64, &'static str> {
        let name = format!("{}\n", selection.name);
        let target = selection.target();
        let command = self.rclone_command(&[
            "cat",
            &target,
            "--max-depth",
            "1",
            "--files-from-raw",
            "-",
            "--drive-skip-shortcuts",
            "--drive-skip-gdocs",
            "--fast-list=false",
            "--ignore-case=false",
            "--log-level",
            "ERROR",
        ]);
        self.read_command_output(
            command,
            Some(name.as_bytes()),
            limit,
            destination,
            duration,
            Some(ACCESS),
        )
        .await
    }

    fn rclone_command(&self, args: &[&str]) -> Command {
        let mut command = Command::new(&self.executable);
        command
            .args(args)
            .args([
                "--contimeout",
                "8s",
                "--timeout",
                "15s",
                "--retries",
                "1",
                "--low-level-retries",
                "1",
                "--rc=false",
                "--log-file=",
            ]);
        // PairFinder owns the listing and exact-file selection. Shell filters can
        // silently hide entries or change the filename selection provided on stdin.
        for key in [
            "RCLONE_DIRS_ONLY",
            "RCLONE_EXCLUDE",
            "RCLONE_EXCLUDE_FROM",
            "RCLONE_EXCLUDE_IF_PRESENT",
            "RCLONE_FILES_FROM",
            "RCLONE_FILES_FROM0",
            "RCLONE_FILES_FROM_RAW",
            "RCLONE_FILES_ONLY",
            "RCLONE_FILTER",
            "RCLONE_FILTER_FROM",
            "RCLONE_HASH_FILTER",
            "RCLONE_IGNORE_CASE",
            "RCLONE_INCLUDE",
            "RCLONE_INCLUDE_FROM",
            "RCLONE_MAX_AGE",
            "RCLONE_MAX_SIZE",
            "RCLONE_METADATA_EXCLUDE",
            "RCLONE_METADATA_EXCLUDE_FROM",
            "RCLONE_METADATA_FILTER",
            "RCLONE_METADATA_FILTER_FROM",
            "RCLONE_METADATA_INCLUDE",
            "RCLONE_METADATA_INCLUDE_FROM",
            "RCLONE_MIN_AGE",
            "RCLONE_MIN_SIZE",
        ] {
            command.env_remove(key);
        }
        // rclone applies backend-wide environment options before the selected
        // remote's config. Keep credentials and the Drive view scoped to that remote.
        for (key, _) in env::vars_os() {
            if key
                .to_str()
                .is_some_and(|key| key.starts_with("RCLONE_DRIVE_"))
            {
                command.env_remove(key);
            }
        }
        command
    }

    async fn read_command(
        &mut self,
        command: Command,
        input: Option<&[u8]>,
        limit: u64,
        output: &mut impl Write,
        duration: Duration,
    ) -> Result<u64, &'static str> {
        self.read_command_output(command, input, limit, output, duration, None)
            .await
    }

    async fn read_drive_check(
        &mut self,
        mut command: Command,
        output: &mut Vec<u8>,
        incomplete: &'static str,
    ) -> Result<(), &'static str> {
        // Drive queries can emit valid but incomplete JSON and log an error.
        // Keep diagnostics private and require a complete listing for review.
        command.args(["--log-level", "ERROR"]);
        self.read_command_output(
            command,
            None,
            MAX_METADATA,
            output,
            Duration::from_secs(30),
            Some(incomplete),
        )
        .await?;
        Ok(())
    }

    async fn read_command_output(
        &mut self,
        command: Command,
        input: Option<&[u8]>,
        limit: u64,
        output: &mut impl Write,
        duration: Duration,
        fail_on_stderr: Option<&'static str>,
    ) -> Result<u64, &'static str> {
        let (total, status) = self
            .run_command(command, input, limit, output, duration, fail_on_stderr)
            .await?;
        if !status.success() {
            return Err(ACCESS);
        }
        Ok(total)
    }

    async fn run_command(
        &mut self,
        mut command: Command,
        input: Option<&[u8]>,
        limit: u64,
        output: &mut impl Write,
        duration: Duration,
        fail_on_stderr: Option<&'static str>,
    ) -> Result<(u64, ExitStatus), &'static str> {
        let mut child = command
            .stdin(if input.is_some() {
                Stdio::piped()
            } else {
                Stdio::null()
            })
            .stdout(Stdio::piped())
            .stderr(if fail_on_stderr.is_some() {
                Stdio::piped()
            } else {
                Stdio::null()
            })
            .kill_on_drop(true)
            .spawn()
            .map_err(|_| "Can’t start rclone. Check that rclone is installed and executable.")?;
        let mut stdout = child.stdout.take().unwrap();
        let stderr = child.stderr.take().zip(fail_on_stderr);
        let reject_diagnostics = async {
            if let Some((mut stderr, error)) = stderr {
                if !matches!(stderr.read(&mut [0u8; 1]).await, Ok(0)) {
                    return Err(error);
                }
            }
            Ok(())
        };
        let read_output = async {
            if let Some(input) = input {
                child
                    .stdin
                    .take()
                    .unwrap()
                    .write_all(input)
                    .await
                    .map_err(|_| ACCESS)?;
            }
            let mut bytes = vec![0u8; 32 * 1024];
            let mut total = 0;
            loop {
                let count = stdout.read(&mut bytes).await.map_err(|_| ACCESS)?;
                if count == 0 {
                    break;
                }
                total += count as u64;
                if total > limit {
                    return Err("The Google Drive response exceeded the browser’s size limit.");
                }
                output.write_all(&bytes[..count]).map_err(|_| DESTINATION)?;
            }
            let status = child.wait().await.map_err(|_| ACCESS)?;
            Ok((total, status))
        };
        let work =
            async { tokio::try_join!(read_output, reject_diagnostics).map(|(result, ())| result) };
        let result = tokio::select! {
            biased;
            _ = self.terminate.recv() => Err(CANCELLED),
            _ = self.interrupt.recv() => Err(CANCELLED),
            result = timeout(duration, work) => result.unwrap_or(Err("The Google Drive request timed out.")),
        };
        if result.is_err() {
            let _ = child.kill().await;
            let _ = child.wait().await;
        }
        result
    }
}

fn listed_entries(rows: Vec<DriveRow>) -> Result<Vec<Entry>, &'static str> {
    if rows.len() > MAX_ENTRIES {
        return Err("This folder has too many entries. Choose a smaller folder path.");
    }
    let mut counts = BTreeMap::<String, usize>::new();
    for row in &rows {
        *counts.entry(row.name.clone()).or_default() += 1;
    }
    let mut entries: Vec<_> = rows
        .into_iter()
        .filter_map(|row| {
            if !valid_leaf(&row.name) || counts.get(&row.name) != Some(&1) || row.id.is_empty() {
                return None;
            }
            let text = !row.is_dir && is_text_file(&row.name, &row.mime_type);
            Some(Entry {
                name: row.name,
                id: row.id,
                directory: row.is_dir,
                size: u64::try_from(row.size).ok().filter(|_| !row.is_dir),
                sha256: row
                    .hashes
                    .get("sha256")
                    .filter(|hash| valid_hash(hash))
                    .map(|hash| hash.to_ascii_lowercase()),
                text,
            })
        })
        .collect();
    entries
        .sort_by(|left, right| (!left.directory, &left.name).cmp(&(!right.directory, &right.name)));
    Ok(entries)
}

fn is_text_file(name: &str, mime_type: &str) -> bool {
    let mime_type = mime_type
        .split(';')
        .next()
        .unwrap_or_default()
        .trim()
        .to_ascii_lowercase();
    match mime_type.as_str() {
        "" | "application/octet-stream" => {
            const TEXT_EXTENSIONS: &[&str] = &[
                "txt", "md", "markdown", "csv", "tsv", "log", "json", "xml", "yaml", "yml", "toml",
            ];
            Path::new(name)
                .extension()
                .and_then(OsStr::to_str)
                .is_some_and(|extension| {
                    TEXT_EXTENSIONS
                        .iter()
                        .any(|candidate| extension.eq_ignore_ascii_case(candidate))
                })
        }
        "application/json" | "application/xml" => true,
        _ => mime_type.starts_with("text/"),
    }
}

fn relay_arg(value: &OsStr) -> Result<&str, &'static str> {
    value
        .to_str()
        .ok_or("Review the SMB file and destination again.")
}

fn valid_remote(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 255
        && !name.starts_with('-')
        && name.trim() == name
        && name
            .chars()
            .all(|character| character.is_alphanumeric() || "._-+@ ".contains(character))
}

fn has_remote_env_override(namespace: &str) -> bool {
    env::vars_os().any(|(key, _)| {
        let Some(key) = key
            .to_str()
            .and_then(|key| key.strip_prefix("RCLONE_CONFIG_"))
        else {
            return false;
        };
        let mut key = key.chars();
        // Go and Rust may use different Unicode versions. For the collision
        // check only, compare non-ASCII key characters in the same casing.
        let matches_namespace = namespace.chars().all(|expected| {
            key.next().is_some_and(|character| {
                character == expected
                    || (!character.is_ascii() && simple_uppercase(character) == expected)
            })
        });
        matches_namespace && key.next() == Some('_') && key.next().is_some()
    })
}

fn simple_uppercase(character: char) -> char {
    // Use single-character mappings, as rclone does, and preserve punctuation.
    match character {
        // These Greek letters have single-character uppercase forms even
        // though Rust's full uppercase mapping expands them.
        '\u{1f80}'..='\u{1f87}' | '\u{1f90}'..='\u{1f97}' | '\u{1fa0}'..='\u{1fa7}' => {
            char::from_u32(character as u32 + 8).unwrap_or(character)
        }
        '\u{1fb3}' => '\u{1fbc}',
        '\u{1fc3}' => '\u{1fcc}',
        '\u{1ff3}' => '\u{1ffc}',
        _ => {
            let mut uppercase = character.to_uppercase();
            match (uppercase.next(), uppercase.next()) {
                (Some(uppercase), None) => uppercase,
                _ => character,
            }
        }
    }
}

fn valid_leaf(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= MAX_LEAF_BYTES
        && name != "."
        && name != ".."
        && !name.contains(['/', '\\'])
        && !name.chars().any(char::is_control)
}

fn valid_folder(path: &str) -> bool {
    path.len() <= 4096 && (path.is_empty() || path.split('/').all(valid_leaf))
}

fn valid_hash(hash: &str) -> bool {
    hash.len() == 64 && hash.bytes().all(|byte| byte.is_ascii_hexdigit())
}

fn expected_folder_id(id: Option<&OsString>) -> Result<Option<&str>, &'static str> {
    id.map(|id| {
        id.to_str()
            .filter(|id| !id.is_empty())
            .ok_or(FOLDER_CHANGED)
    })
    .transpose()
}

fn selection<'a>(
    remote: &'a str,
    folder: &'a str,
    folder_id: Option<&'a OsString>,
    name: &'a OsString,
    id: &'a OsString,
    sha256: &'a OsString,
) -> Result<Selection<'a>, &'static str> {
    Ok(Selection {
        remote,
        folder,
        folder_id: expected_folder_id(folder_id)?,
        name: name
            .to_str()
            .filter(|name| valid_leaf(name))
            .ok_or(SOURCE_CHANGED)?,
        id: id
            .to_str()
            .filter(|id| !id.is_empty())
            .ok_or(SOURCE_CHANGED)?,
        sha256: sha256
            .to_str()
            .filter(|hash| valid_hash(hash))
            .ok_or("Google Drive did not provide a SHA-256 for this file.")?,
    })
}

fn checksum(bytes: &[u8]) -> String {
    format!("{:x}", Sha256::digest(bytes))
}

struct VerifiedWriter<'a> {
    file: &'a mut fs::File,
    digest: Sha256,
}

impl Write for VerifiedWriter<'_> {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        let written = self.file.write(bytes)?;
        self.digest.update(&bytes[..written]);
        Ok(written)
    }

    fn flush(&mut self) -> io::Result<()> {
        self.file.flush()
    }
}

// The native picker records the same device, inode and creation time before approval.
fn download_folder_identity(info: &rustix::fs::Stat) -> String {
    #[cfg(target_os = "macos")]
    return format!(
        "{}:{}:{}:{}",
        info.st_dev, info.st_ino, info.st_birthtime, info.st_birthtime_nsec
    );
    #[cfg(not(target_os = "macos"))]
    return format!("{}:{}", info.st_dev, info.st_ino);
}

fn protect_destination(
    requested: &Path,
    destination: &Path,
    protected: &[OsString],
) -> Result<(), &'static str> {
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    for root in protected {
        for path in [requested, destination] {
            pairfinder_core::operation_journal::protect_journal_path(Path::new(root), path)
                .map_err(|_| DESTINATION)?;
        }
    }
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    if !protected.is_empty() {
        return Err(DESTINATION);
    }
    Ok(())
}
