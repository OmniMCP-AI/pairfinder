use super::{
    listed_entries, valid_hash, valid_leaf, Bridge, DriveRow, VerifiedWriter, CANCELLED,
    MAX_ENTRIES,
};
use rustix::fs::{open, Mode, OFlags};
use serde::{Deserialize, Serialize};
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
// rclone's documented exit status for --error-on-no-transfer.
const RCLONE_NO_TRANSFER: i32 = 9;
const DESTINATION: &str =
    "Choose a unique, accessible Google Drive subfolder and save it again if it has moved.";
const DESTINATION_CHANGED: &str =
    "The Google Drive folder changed. Browse the destination and select it again.";
const READ_ONLY_REMOTE: &str = "This Google Drive remote is configured for read-only access. Choose a remote configured for uploads.";
const SOURCE: &str = "Choose an accessible regular file directly on a mounted SMB share. If the file changed, review it again.";
const LOCAL_STAGE: &str =
    "Can’t stage the SMB file. Check the share connection and available space on this Mac.";
pub(super) const CREATE_HELPER_UNAVAILABLE: &str =
    "The reviewed create-only Google Drive upload helper is unavailable. Check its configured path.";
const CONFIG_PATH: &str =
    "PairFinder couldn’t find the rclone configuration for the create-only upload.";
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
            .is_some_and(|config| config.read_only)
        {
            return Err(READ_ONLY_REMOTE);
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
        let create_only = self.relay_create_helper()?.is_some();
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
        Ok(
            json!({"copyName": name, "sourceIdentity": info.identity, "size": info.size, "maxUpload": MAX_UPLOAD, "createOnly": create_only}),
        )
    }

    pub(super) async fn relay_check(
        &mut self,
        remote: &str,
        folder: &str,
        id: &str,
        source: &str,
        nonce: &str,
    ) -> Result<Value, &'static str> {
        let name = copy_name(source, nonce)?;
        self.relay_destination(remote, folder, Some(id)).await?;
        // A name lookup provides evidence for manual recovery. Only upload
        // verification has the expected hash and marker for the attempt.
        let matches = self.relay_copy_rows(remote, id, &name).await?.len();
        Ok(json!({"copyName": name, "copyMatches": matches}))
    }

    pub(super) async fn relay_upload(
        &mut self,
        remote: &str,
        folder: &str,
        id: &str,
        source: &str,
        nonce: &str,
        identity: &str,
        size: u64,
    ) -> Result<Value, &'static str> {
        let helper = self.relay_create_helper()?.map(Path::to_owned);
        let name = copy_name(source, nonce)?;
        if size > MAX_UPLOAD || !valid_hash(identity) {
            return Err(SOURCE);
        }
        // Only one adapter on this Mac can confirm a given review at a time.
        let stage = tempfile::Builder::new()
            .prefix(&format!(".pairfinder-relay-{nonce}"))
            .rand_bytes(0)
            .permissions(fs::Permissions::from_mode(0o700))
            .tempdir()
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
        let command = self.source_worker(&["__relay-source", source, identity, &size_arg])?;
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
        let command = if let Some(helper) = &helper {
            self.create_only_command(helper, remote, id, &name, transfer_id, path)
                .await?
        } else {
            self.stock_upload_command(remote, id, &name, transfer_id, path)?
        };
        let (_, status) = self
            .run_command(command, None, 0, &mut io::sink(), TRANSFER_TIMEOUT, None)
            .await
            .map_err(unconfirmed)?;
        let skipped = helper.is_none() && status.code() == Some(RCLONE_NO_TRANSFER);
        if !status.success() && !skipped {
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
        if skipped {
            return Err(if rows.is_empty() {
                UNCERTAIN
            } else {
                COLLISION
            });
        }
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

    pub(super) fn relay_create_helper(&self) -> Result<Option<&Path>, &'static str> {
        match self.create_helper.as_deref() {
            Some(path) if !path.is_absolute() || !path.is_file() => Err(CREATE_HELPER_UNAVAILABLE),
            helper => Ok(helper),
        }
    }

    async fn create_only_command(
        &mut self,
        helper: &Path,
        remote: &str,
        id: &str,
        name: &str,
        transfer_id: &str,
        path: &Path,
    ) -> Result<Command, &'static str> {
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
        let mut command = Command::new(helper);
        command
            .arg(paths.config)
            .args([remote, id, name, transfer_id])
            .arg(path);
        isolate_relay_environment(&mut command);
        Ok(command)
    }

    fn stock_upload_command(
        &self,
        remote: &str,
        id: &str,
        name: &str,
        transfer_id: &str,
        path: &Path,
    ) -> Result<Command, &'static str> {
        Ok(self.relay_command(&[
            "copyto",
            path.to_str().ok_or(LOCAL_STAGE)?,
            &format!("{remote}:{name}"),
            "--drive-root-folder-id",
            id,
            "--ignore-existing",
            "--error-on-no-transfer",
            "--immutable",
            "--inplace",
            // A retryable error can leave a committed copy. Both rclone
            // retry layers can repeat the upload and resolve the name again.
            "--retries=1",
            "--low-level-retries=1",
            "--stats=0",
            "--metadata",
            "--metadata-set",
            &format!("{TRANSFER_PROPERTY}={transfer_id}"),
            // rclone's standard path encoding as the Drive encoding passes
            // the reviewed UTF-8 filename through unchanged.
            "--drive-encoding=Slash,Ctl,Del,Dot",
            // Shared and starred views replace the parent-ID predicate on a
            // root lookup. The transfer must search the same live namespace
            // as the exact-name check above, regardless of remote settings.
            "--drive-shared-with-me=false",
            "--drive-starred-only=false",
            "--drive-trashed-only=false",
            "--drive-skip-shortcuts",
            "--drive-skip-gdocs",
            "--drive-import-formats=",
        ]))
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
    let name = format!("PairFinder-{nonce}-{leaf}");
    if !valid_leaf(&name) {
        return Err("This filename is too long for a uniquely named Drive copy.");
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
