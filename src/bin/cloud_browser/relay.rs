use super::{
    listed_entries, valid_hash, valid_leaf, Bridge, DriveRow, VerifiedWriter, CANCELLED,
    MAX_ENTRIES, MAX_LEAF_BYTES,
};
use rustix::fs::{access, open, Access, Mode, OFlags};
use serde::{Deserialize, Serialize};
use serde_json::value::RawValue;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use std::env;
use std::fs::{self, File, Metadata};
use std::io::{self, Read, Write};
use std::os::fd::AsRawFd;
use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::time::Duration;
use tokio::process::Command;

const MAX_UPLOAD: u64 = 512 * 1024 * 1024;
const TRANSFER_PROPERTY: &str = "pairfinder-relay-id";
const TRANSFER_TIMEOUT: Duration = Duration::from_secs(300);
const DESTINATION: &str =
    "Choose a unique, accessible Google Drive subfolder and save it again if it has moved.";
const DESTINATION_CHANGED: &str =
    "The Google Drive folder changed. Browse the destination and select it again.";
const MISSING_CREATE_SCOPE: &str = "This Google Drive remote has no configured OAuth scope for creating files. Choose a remote configured for uploads.";
const SOURCE: &str = "Choose an accessible regular file directly on a mounted SMB share. If the file changed, review it again.";
const LOCAL_STAGE: &str =
    "Can’t stage the SMB file. Check the share connection and available space on this Mac.";
const CREATE_HELPER_UNAVAILABLE: &str = "The create-only Google Drive upload helper is unavailable. Set PAIRFINDER_DRIVE_CREATE to its absolute executable path, or unset it and use a build with the helper included.";
const CONFIG_PATH: &str =
    "PairFinder couldn’t find the rclone configuration for the create-only upload.";
const ACCOUNT_UNVERIFIED: &str =
    "PairFinder couldn’t verify the Google Drive account. Check the selected rclone remote and update the create-only helper if needed.";
const ACCOUNT_CHANGED: &str =
    "The authenticated Google Drive account changed. Reopen this review before uploading.";
const CHECK_ACCOUNT_CHANGED: &str =
    "The authenticated Google Drive account changed. Reconnect the reviewed account to check this copy.";
const ACCOUNT_MISMATCH_EXIT: i32 = 3;
pub(super) const REVIEW_REQUIRED: &str =
    "Review the SMB file again to approve a create-only Google Drive copy with the selected account.";
pub(super) const CHECK_REVIEW_REQUIRED: &str =
    "Checking this copy requires the reviewed Google Drive account. Update the adapter if needed.";
const STAGE_EXISTS: &str = "This reviewed copy is already being sent or has temporary files from an interrupted relay. Check Drive before reviewing it again.";
const COLLISION: &str =
    "The reviewed copy name already exists in Google Drive. Review again to create a new name.";
const COLLISION_AFTER_UPLOAD: &str = "Drive listed more than one match for the reviewed copy name. Check that name in Drive before retrying.";
const DRIVE_CHECK_FAILED: &str =
    "PairFinder couldn’t verify the Google Drive folder or copy name. Check the account and folder before trying again.";
const UNCERTAIN: &str = "The upload could not be confirmed. Check Drive access and look for the reviewed copy name before retrying.";
const CANCELLED_UPLOAD: &str =
    "Upload cancelled. Check Google Drive for the reviewed copy name before retrying.";

#[derive(Serialize, Deserialize)]
struct SourceInfo {
    size: u64,
    identity: String,
}

pub(super) struct UploadApproval<'a> {
    pub(super) source_identity: &'a str,
    pub(super) account_identity: &'a str,
    pub(super) size: u64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct DriveFile {
    id: String,
    name: String,
    mime_type: String,
    parents: Vec<String>,
    #[serde(default)]
    trashed: bool,
    size: Option<String>,
    sha256_checksum: Option<String>,
    #[serde(default)]
    properties: BTreeMap<String, String>,
}

#[derive(Deserialize)]
struct RclonePaths {
    config: PathBuf,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ReviewedAccount {
    account_identity: String,
    account_label: Option<Box<RawValue>>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct CopyCheck {
    copy_matches: usize,
}

// A saved Drive path is resolved to a plain object ID one component at a time. A
// duplicate or a shortcut must never pick the parent of an upload.
impl Bridge {
    pub(super) async fn check_relay_write_scope(
        &mut self,
        remote: &str,
    ) -> Result<(), &'static str> {
        if self
            .drive_config(remote, true)
            .await?
            .is_some_and(|config| !config.has_create_scope)
        {
            return Err(MISSING_CREATE_SCOPE);
        }
        Ok(())
    }

    pub(super) async fn relay_list(
        &mut self,
        remote: &str,
        folder: &str,
        expected: Option<&str>,
    ) -> Result<Value, &'static str> {
        let id = match (folder, expected) {
            ("", None) => None,
            _ => Some(self.relay_destination(remote, folder, expected).await?),
        };
        let mut entries = listed_entries(self.relay_rows(remote, id.as_deref()).await?)?;
        entries.retain(|entry| valid_id(&entry.id));
        let location = self
            .drive_config(remote, true)
            .await?
            .map(|config| config.location);
        Ok(json!({
            "entries": entries, "remote": remote, "folder": folder,
            "location": location, "destinationID": id
        }))
    }

    pub(super) async fn relay_destination(
        &mut self,
        remote: &str,
        folder: &str,
        expected: Option<&str>,
    ) -> Result<String, &'static str> {
        let parts: Vec<_> = folder.split('/').collect();
        if folder.is_empty() || parts.len() > 16 {
            return Err(DESTINATION);
        }
        let mut parent = None;
        for part in parts {
            let rows = self.relay_rows(remote, parent.as_deref()).await?;
            let mut matches = rows.into_iter().filter(|row| row.name == part);
            let next = matches.next().ok_or(DESTINATION)?;
            if matches.next().is_some() || !next.is_dir || !valid_id(&next.id) {
                return Err(DESTINATION);
            }
            parent = Some(next.id);
        }
        let id = parent.ok_or(DESTINATION)?;
        if expected.is_some_and(|expected| expected != id) {
            return Err(DESTINATION_CHANGED);
        }
        Ok(id)
    }

    pub(super) async fn relay_review(
        &mut self,
        remote: &str,
        folder: &str,
        id: &str,
        source: &str,
        nonce: &str,
    ) -> Result<Value, &'static str> {
        let helper = self.relay_create_helper()?.to_owned();
        let name = copy_name(source, nonce)?;
        let mut bytes = Vec::new();
        let command = self.source_worker(&["__relay-source", source])?;
        self.read_command(command, None, 2048, &mut bytes, Duration::from_secs(30))
            .await
            .map_err(|error| if error == CANCELLED { error } else { SOURCE })?;
        let info: SourceInfo = serde_json::from_slice(&bytes).map_err(|_| SOURCE)?;
        if info.size > MAX_UPLOAD {
            return Err("PairFinder can send one SMB file of up to 512 MiB.");
        }
        self.relay_destination(remote, folder, Some(id)).await?;
        self.check_copy_name(remote, id, &name).await?;
        let config = self.relay_config_path().await?;
        let (account_identity, account_label) =
            self.relay_account(&helper, &config, remote).await?;
        Ok(json!({
            "copyName": name, "sourceIdentity": info.identity,
            "accountIdentity": account_identity, "accountLabel": account_label,
            "size": info.size, "maxUpload": MAX_UPLOAD, "createOnly": true,
        }))
    }

    async fn relay_account(
        &mut self,
        helper: &Path,
        config: &Path,
        remote: &str,
    ) -> Result<(String, Option<String>), &'static str> {
        let mut bytes = Vec::new();
        let mut command = Command::new(helper);
        command.arg("--describe-account").arg(config).arg(remote);
        isolate_relay_environment(&mut command);
        let (length, status) = self
            .run_command(
                command,
                None,
                2048,
                &mut bytes,
                Duration::from_secs(30),
                None,
            )
            .await
            .map_err(account_review_error)?;
        if !status.success() {
            // A legacy helper rejects the new flag before authenticating. Current
            // helpers use a different exit code for a failed account description.
            if length != 0 || status.code() != Some(1) {
                return Err(ACCOUNT_UNVERIFIED);
            }
            let mut command = Command::new(helper);
            command.arg("--identify").arg(config).arg(remote);
            isolate_relay_environment(&mut command);
            self.read_command(command, None, 65, &mut bytes, Duration::from_secs(30))
                .await
                .map_err(account_review_error)?;
            let identity = std::str::from_utf8(&bytes)
                .ok()
                .and_then(|line| line.strip_suffix('\n'))
                .filter(|identity| valid_account_identity(identity))
                .ok_or(ACCOUNT_UNVERIFIED)?;
            return Ok((identity.to_owned(), None));
        }
        let account: ReviewedAccount =
            serde_json::from_slice(&bytes).map_err(|_| ACCOUNT_UNVERIFIED)?;
        if !valid_account_identity(&account.account_identity) {
            return Err(ACCOUNT_UNVERIFIED);
        }
        let label = account
            .account_label
            .and_then(|label| serde_json::from_str::<String>(label.get()).ok())
            .filter(|label| valid_account_label(label));
        Ok((account.account_identity, label))
    }

    pub(super) async fn relay_check(
        &mut self,
        remote: &str,
        folder: &str,
        id: &str,
        source: &str,
        nonce: &str,
        account_identity: &str,
    ) -> Result<Value, &'static str> {
        if !valid_account_identity(account_identity) {
            return Err(CHECK_REVIEW_REQUIRED);
        }
        let helper = self.relay_create_helper()?.to_owned();
        let name = copy_name(source, nonce)?;
        self.relay_destination(remote, folder, Some(id)).await?;
        let config = self.relay_config_path().await?;
        // A name lookup provides evidence for manual recovery. Only upload
        // verification has the expected hash and marker for the attempt.
        let mut command = Command::new(helper);
        command
            .arg("--check-copy")
            .arg(config)
            .args([remote, id, &name, account_identity]);
        isolate_relay_environment(&mut command);
        let mut bytes = Vec::new();
        let (_, status) = self
            .run_command(
                command,
                None,
                128,
                &mut bytes,
                Duration::from_secs(30),
                None,
            )
            .await
            .map_err(|error| {
                if error == CANCELLED {
                    error
                } else {
                    DRIVE_CHECK_FAILED
                }
            })?;
        if status.code() == Some(ACCOUNT_MISMATCH_EXIT) {
            return Err(CHECK_ACCOUNT_CHANGED);
        }
        if !status.success() {
            return Err(DRIVE_CHECK_FAILED);
        }
        let reply: CopyCheck = serde_json::from_slice(&bytes).map_err(|_| DRIVE_CHECK_FAILED)?;
        if reply.copy_matches > MAX_ENTRIES {
            return Err(DRIVE_CHECK_FAILED);
        }
        self.relay_destination(remote, folder, Some(id)).await?;
        Ok(json!({"copyName": name, "copyMatches": reply.copy_matches}))
    }

    pub(super) async fn relay_upload(
        &mut self,
        remote: &str,
        folder: &str,
        id: &str,
        source: &str,
        nonce: &str,
        approval: UploadApproval<'_>,
    ) -> Result<Value, &'static str> {
        let UploadApproval {
            source_identity,
            account_identity,
            size,
        } = approval;
        if !valid_account_identity(account_identity) {
            return Err(REVIEW_REQUIRED);
        }
        let helper = self.relay_create_helper()?.to_owned();
        let name = copy_name(source, nonce)?;
        if size > MAX_UPLOAD || !valid_hash(source_identity) {
            return Err(SOURCE);
        }
        self.relay_destination(remote, folder, Some(id)).await?;
        self.check_copy_name(remote, id, &name).await?;

        // Only one adapter on this Mac can confirm a given review at a time.
        let root = relay_stage_root().map_err(|_| LOCAL_STAGE)?;
        let stage = tempfile::Builder::new()
            .prefix(&format!(".pairfinder-relay-{nonce}"))
            .rand_bytes(0)
            .permissions(fs::Permissions::from_mode(0o700))
            .tempdir_in(root)
            .map_err(|error| match error.kind() {
                io::ErrorKind::AlreadyExists => STAGE_EXISTS,
                _ => LOCAL_STAGE,
            })?;
        // Every attempt keeps a different Drive marker, even after a retry of the same review.
        let mut payload = tempfile::Builder::new()
            .prefix("payload-")
            .rand_bytes(24)
            .tempfile_in(stage.path())
            .map_err(|_| LOCAL_STAGE)?;
        let mut content = VerifiedWriter {
            file: payload.as_file_mut(),
            digest: Sha256::new(),
        };
        let size_arg = size.to_string();
        let command =
            self.source_worker(&["__relay-source", source, source_identity, &size_arg])?;
        let count = self
            .read_command(command, None, size, &mut content, TRANSFER_TIMEOUT)
            .await
            .map_err(|error| {
                if error == CANCELLED {
                    error
                } else {
                    LOCAL_STAGE
                }
            })?;
        if count != size {
            return Err(SOURCE);
        }
        let digest = format!("{:x}", content.digest.finalize());
        let path = payload.path();
        let transfer_id = path
            .file_name()
            .and_then(|name| name.to_str())
            .ok_or(LOCAL_STAGE)?;
        self.check_account(remote, true).await?;
        self.check_relay_write_scope(remote).await?;
        self.relay_destination(remote, folder, Some(id)).await?;
        self.check_copy_name(remote, id, &name).await?;
        let config = self.relay_config_path().await?;
        let mut command = Command::new(helper);
        command
            .arg(config)
            .args([remote, id, &name, transfer_id])
            .arg(path)
            .arg(account_identity);
        isolate_relay_environment(&mut command);
        let (_, status) = self
            .run_command(command, None, 0, &mut io::sink(), TRANSFER_TIMEOUT, None)
            .await
            .map_err(unconfirmed)?;
        if status.code() == Some(ACCOUNT_MISMATCH_EXIT) {
            return Err(ACCOUNT_CHANGED);
        }
        if !status.success() {
            return Err(UNCERTAIN);
        }
        // Use the same scoped selector again before reporting an upload to this path.
        self.relay_destination(remote, folder, Some(id))
            .await
            .map_err(unconfirmed)?;
        let rows = self
            .relay_copy_rows(remote, id, &name)
            .await
            .map_err(unconfirmed)?;
        let uploaded = match rows.as_slice() {
            [uploaded] => uploaded,
            [] => return Err(UNCERTAIN),
            _ => return Err(COLLISION_AFTER_UPLOAD),
        };
        if uploaded.mime_type.is_empty()
            || uploaded
                .mime_type
                .starts_with("application/vnd.google-apps.")
            || uploaded.size.as_deref() != Some(&size_arg)
            || !uploaded
                .sha256_checksum
                .as_deref()
                .is_some_and(|hash| hash.eq_ignore_ascii_case(&digest))
            || uploaded
                .properties
                .get(TRANSFER_PROPERTY)
                .map(String::as_str)
                != Some(transfer_id)
        {
            return Err(UNCERTAIN);
        }
        Ok(json!({"uploaded": name}))
    }

    fn relay_create_helper(&self) -> Result<&Path, &'static str> {
        self.create_helper
            .as_deref()
            .filter(|path| {
                path.is_absolute() && path.is_file() && access(*path, Access::EXEC_OK).is_ok()
            })
            .ok_or(CREATE_HELPER_UNAVAILABLE)
    }

    async fn relay_config_path(&mut self) -> Result<PathBuf, &'static str> {
        // Discover the selected rclone installation’s actual config path,
        // including a portable rclone.conf next to its executable.
        let mut bytes = Vec::new();
        let command = self.relay_command(&["rc", "--loopback", "config/paths"]);
        self.read_drive_check(command, &mut bytes, CONFIG_PATH)
            .await?;
        let paths: RclonePaths = serde_json::from_slice(&bytes).map_err(|_| CONFIG_PATH)?;
        if !paths.config.is_absolute() {
            return Err(CONFIG_PATH);
        }
        Ok(paths.config)
    }

    async fn check_copy_name(
        &mut self,
        remote: &str,
        id: &str,
        name: &str,
    ) -> Result<(), &'static str> {
        if !self.relay_copy_rows(remote, id, name).await?.is_empty() {
            return Err(COLLISION);
        }
        Ok(())
    }

    async fn relay_copy_rows(
        &mut self,
        remote: &str,
        id: &str,
        name: &str,
    ) -> Result<Vec<DriveFile>, &'static str> {
        if !valid_id(id) {
            return Err(DESTINATION);
        }
        // A normal lsjson listing can rewrite native document names and
        // substitute shortcut targets for their entries.
        let name_literal = name.replace('\\', "\\\\").replace('\'', "\\'");
        let query = format!("'{id}' in parents and trashed = false and name = '{name_literal}'");
        let mut bytes = Vec::new();
        let command = self.relay_command(&[
            "backend",
            "query",
            &format!("{remote}:"),
            &query,
            "--json",
            "--drive-root-folder-id",
            id,
            "--drive-shared-with-me=false",
            "--metadata",
        ]);
        self.read_drive_check(command, &mut bytes, DRIVE_CHECK_FAILED)
            .await?;
        // rclone serializes an empty Drive query as null.
        let rows = serde_json::from_slice::<Option<Vec<DriveFile>>>(&bytes)
            .map_err(|_| super::INVALID_RESPONSE)?
            .unwrap_or_default();
        if rows.len() > MAX_ENTRIES
            || rows.iter().any(|row| {
                row.name != name
                    || row.parents.as_slice() != [id]
                    || row.trashed
                    || !valid_id(&row.id)
            })
        {
            return Err(super::INVALID_RESPONSE);
        }
        Ok(rows)
    }

    async fn relay_rows(
        &mut self,
        remote: &str,
        id: Option<&str>,
    ) -> Result<Vec<DriveRow>, &'static str> {
        let root = format!("{remote}:");
        let mut args = vec![
            "lsjson",
            &root,
            "--max-depth",
            "1",
            "--recursive=false",
            "--hash-type",
            "sha256",
            "--fast-list=false",
            "--drive-skip-shortcuts=false",
            "--drive-skip-gdocs=false",
            "--drive-show-all-gdocs=true",
            "--drive-auth-owner-only=false",
            "--drive-starred-only=false",
            "--drive-trashed-only=false",
            "--drive-shared-with-me=false",
        ];
        if let Some(id) = id {
            args.extend(["--drive-root-folder-id", id]);
        }
        let mut bytes = Vec::new();
        let command = self.relay_command(&args);
        self.read_drive_check(command, &mut bytes, DRIVE_CHECK_FAILED)
            .await?;
        let rows: Vec<DriveRow> =
            serde_json::from_slice(&bytes).map_err(|_| super::INVALID_RESPONSE)?;
        if rows.len() > MAX_ENTRIES {
            return Err("This folder has too many entries. Choose a smaller folder path.");
        }
        Ok(rows)
    }

    pub(super) fn relay_command(&self, args: &[&str]) -> Command {
        let mut command = self.rclone_command(args);
        isolate_relay_environment(&mut command);
        command
    }

    fn source_worker(&self, args: &[&str]) -> Result<Command, &'static str> {
        let executable = env::current_exe().map_err(|_| LOCAL_STAGE)?;
        #[cfg(test)]
        let executable = self.source_fixture.as_ref().cloned().unwrap_or(executable);
        let mut command = Command::new(executable);
        command.args(args);
        Ok(command)
    }
}

#[cfg(target_os = "macos")]
fn relay_stage_root() -> io::Result<PathBuf> {
    use std::ffi::{CStr, OsStr};
    use std::os::unix::ffi::OsStrExt;

    // macOS assigns a temporary directory per user independently of TMPDIR.
    let mut buffer = [0u8; libc::PATH_MAX as usize];
    // confstr writes up to the supplied capacity and reports the size including the NUL.
    let length = unsafe {
        libc::confstr(
            libc::_CS_DARWIN_USER_TEMP_DIR,
            buffer.as_mut_ptr().cast(),
            buffer.len(),
        )
    };
    let path = buffer
        .get(..length)
        .and_then(|bytes| CStr::from_bytes_with_nul(bytes).ok())
        .map(|path| PathBuf::from(OsStr::from_bytes(path.to_bytes())))
        .filter(|path| path.is_absolute())
        .ok_or_else(|| io::Error::other("Invalid macOS user temporary directory"))?;
    let directory = open(
        &path,
        OFlags::RDONLY | OFlags::CLOEXEC | OFlags::DIRECTORY,
        Mode::empty(),
    )?;
    if rustix::fs::fstatfs(&directory)?.f_flags & libc::MNT_LOCAL as u32 == 0 {
        return Err(io::Error::other(
            "The macOS user temporary directory is not local",
        ));
    }
    Ok(path)
}

#[cfg(not(target_os = "macos"))]
fn relay_stage_root() -> io::Result<PathBuf> {
    Ok(tempfile::env::temp_dir())
}

fn isolate_relay_environment(command: &mut Command) {
    // Strip inherited filters, dry-run, metadata and transforms while keeping
    // the user's selected rclone configuration and password mechanism.
    for (key, _) in env::vars_os() {
        if key.to_str().is_some_and(|key| {
            key.starts_with("RCLONE_")
                && !matches!(
                    key,
                    "RCLONE_CONFIG" | "RCLONE_CONFIG_PASS" | "RCLONE_PASSWORD_COMMAND"
                )
        }) {
            command.env_remove(key);
        }
    }
}

fn valid_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 255
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"-_".contains(&b))
}

fn valid_account_identity(identity: &str) -> bool {
    identity.len() == 64
        && identity
            .bytes()
            .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
}

fn valid_account_label(label: &str) -> bool {
    !label.trim().is_empty()
        && label.len() <= 254
        && !label.contains(|character: char| {
            character.is_control()
                || matches!(
                    character,
                    '\u{061c}' | '\u{200e}'..='\u{200f}' | '\u{2028}'..='\u{202e}'
                    | '\u{2066}'..='\u{2069}' | '\u{fffd}'
                )
        })
}

fn account_review_error(error: &'static str) -> &'static str {
    if error == CANCELLED {
        CANCELLED
    } else {
        ACCOUNT_UNVERIFIED
    }
}

fn copy_name(source: &str, nonce: &str) -> Result<String, &'static str> {
    let path = Path::new(source);
    let leaf = path
        .file_name()
        .and_then(|name| name.to_str())
        .ok_or(SOURCE)?;
    if !path.is_absolute()
        || !valid_leaf(leaf)
        || nonce.len() != 32
        || !nonce.bytes().all(|b| b.is_ascii_hexdigit())
    {
        return Err(SOURCE);
    }
    let mut name = format!("PairFinder-{nonce}-");
    let available = MAX_LEAF_BYTES - name.len();
    if leaf.len() <= available {
        name.push_str(leaf);
        return Ok(name);
    }

    let (stem, extension) = leaf
        .rfind('.')
        .map(|dot| leaf.split_at(dot))
        .filter(|(stem, extension)| !stem.trim_matches('.').is_empty() && extension.len() > 1)
        .unwrap_or((leaf, ""));
    let end = stem.floor_char_boundary(available.saturating_sub(extension.len()));
    if stem[..end].trim_matches('.').is_empty() {
        // Drop the extension if it leaves no room for a usable stem.
        name.push_str(&stem[..stem.floor_char_boundary(available)]);
    } else {
        name.push_str(&stem[..end]);
        name.push_str(extension);
    }
    Ok(name)
}

fn unconfirmed(error: &'static str) -> &'static str {
    if error == CANCELLED {
        CANCELLED_UPLOAD
    } else {
        UNCERTAIN
    }
}

pub(super) fn source_main(args: &[std::ffi::OsString]) -> bool {
    match args {
        [_, source] => open_smb_file(Path::new(source))
            .is_ok_and(|(_, info)| serde_json::to_writer(io::stdout().lock(), &info).is_ok()),
        [_, source, identity, size] => {
            let Some(size) = size.to_str().and_then(|value| value.parse::<u64>().ok()) else {
                return false;
            };
            let path = Path::new(source);
            let Ok((mut file, before)) = open_smb_file(path) else {
                return false;
            };
            if before.identity != identity.to_string_lossy()
                || before.size != size
                || size > MAX_UPLOAD
            {
                return false;
            }
            let mut stdout = io::stdout().lock();
            let count = io::copy(&mut (&mut file).take(size + 1), &mut stdout);
            count.is_ok_and(|count| count == size)
                && stdout.flush().is_ok()
                && file
                    .metadata()
                    .is_ok_and(|metadata| source_info(&metadata).identity == before.identity)
                && open_smb_file(path).is_ok_and(|(_, after)| after.identity == before.identity)
        }
        _ => false,
    }
}

fn source_info(metadata: &Metadata) -> SourceInfo {
    let evidence = [
        metadata.dev(),
        metadata.ino(),
        metadata.len(),
        metadata.mtime() as u64,
        metadata.mtime_nsec() as u64,
        metadata.ctime() as u64,
        metadata.ctime_nsec() as u64,
    ];
    let mut digest = Sha256::new();
    for field in evidence {
        digest.update(field.to_le_bytes());
    }
    SourceInfo {
        size: metadata.len(),
        identity: format!("{:x}", digest.finalize()),
    }
}

fn open_smb_file(path: &Path) -> io::Result<(File, SourceInfo)> {
    if !path.is_absolute() || path.canonicalize()? != path {
        return Err(io::Error::other(SOURCE));
    }
    let file = File::from(open(
        path,
        OFlags::RDONLY | OFlags::CLOEXEC | OFlags::NOFOLLOW | OFlags::NONBLOCK,
        Mode::empty(),
    )?);
    let metadata = file.metadata()?;
    if !metadata.is_file() || !is_smb(&file) {
        return Err(io::Error::other(SOURCE));
    }
    Ok((file, source_info(&metadata)))
}

#[cfg(target_os = "macos")]
fn is_smb(file: &File) -> bool {
    let mut mount = std::mem::MaybeUninit::<libc::statfs>::uninit();
    // fstatfs initializes the record only on success.
    if unsafe { libc::fstatfs(file.as_raw_fd(), mount.as_mut_ptr()) } != 0 {
        return false;
    }
    let mount = unsafe { mount.assume_init() };
    mount.f_fstypename[..6]
        == [
            b's' as i8, b'm' as i8, b'b' as i8, b'f' as i8, b's' as i8, 0,
        ]
}

#[cfg(target_os = "linux")]
fn is_smb(file: &File) -> bool {
    let mut mount = std::mem::MaybeUninit::<libc::statfs>::uninit();
    if unsafe { libc::fstatfs(file.as_raw_fd(), mount.as_mut_ptr()) } != 0 {
        return false;
    }
    let mount = unsafe { mount.assume_init() };
    matches!(mount.f_type as u32, 0xff53_4d42 | 0xfe53_4d42)
}

#[cfg(not(any(target_os = "macos", target_os = "linux")))]
fn is_smb(_: &File) -> bool {
    false
}

#[cfg(test)]
mod tests;
