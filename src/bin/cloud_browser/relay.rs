use super::{
    valid_hash, valid_leaf, Bridge, DriveRow, VerifiedWriter, CANCELLED, MAX_ENTRIES, MAX_METADATA,
};
use rustix::fs::{open, Mode, OFlags};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::env;
use std::fs::{self, File, Metadata};
use std::io::{self, Read, Write};
use std::os::fd::AsRawFd;
use std::os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt};
use std::path::Path;
use std::time::Duration;
use tokio::process::Command;

const MAX_UPLOAD: u64 = 512 * 1024 * 1024;
const TRANSFER_TIMEOUT: Duration = Duration::from_secs(300);
const DESTINATION: &str =
    "Choose a unique, accessible Google Drive subfolder and save it again if it has moved.";
const SOURCE: &str = "Choose an accessible regular file directly on a mounted SMB share. If the file changed, review it again.";
const LOCAL_STAGE: &str =
    "Can’t stage the SMB file. Check the share connection and available space on this Mac.";
const COLLISION: &str =
    "The reviewed copy name already exists in Google Drive. Review again to create a new name.";
const UNCERTAIN: &str = "The upload could not be confirmed. Check Drive access and look for the reviewed copy name before retrying.";
const CANCELLED_UPLOAD: &str =
    "Upload cancelled. Check Google Drive for the reviewed copy name before retrying.";

#[derive(Serialize, Deserialize)]
struct SourceInfo {
    size: u64,
    identity: String,
}

// A saved Drive path is resolved to a plain object ID one component at a time. A
// duplicate or a shortcut must never pick the parent of an upload.
impl Bridge {
    pub(super) async fn relay_destination(
        &mut self,
        remote: &str,
        folder: &str,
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
        parent.ok_or(DESTINATION)
    }

    pub(super) async fn relay_review(
        &mut self,
        remote: &str,
        folder: &str,
        id: &str,
        source: &str,
        nonce: &str,
    ) -> Result<Value, &'static str> {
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
        if self.relay_destination(remote, folder).await? != id {
            return Err(DESTINATION);
        }
        self.check_copy_name(remote, id, &name).await?;
        Ok(
            json!({"copyName": name, "sourceIdentity": info.identity, "size": info.size, "maxUpload": MAX_UPLOAD}),
        )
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
        let name = copy_name(source, nonce)?;
        if size > MAX_UPLOAD || !valid_hash(identity) {
            return Err(SOURCE);
        }
        let stage = tempfile::Builder::new()
            .prefix(".pairfinder-relay-")
            .permissions(fs::Permissions::from_mode(0o700))
            .tempdir()
            .map_err(|_| LOCAL_STAGE)?;
        let path = stage.path().join(&name);
        let mut file = fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&path)
            .map_err(|_| LOCAL_STAGE)?;
        let mut content = VerifiedWriter {
            file: &mut file,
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
        drop(file);
        self.check_account(remote, true).await?;
        if self.relay_destination(remote, folder).await? != id {
            return Err(DESTINATION);
        }
        self.check_copy_name(remote, id, &name).await?;
        let command = self.relay_command(&[
            "copyto",
            path.to_str().ok_or(LOCAL_STAGE)?,
            &format!("{remote}:{name}"),
            "--drive-root-folder-id",
            id,
            "--ignore-existing",
            "--error-on-no-transfer",
            "--immutable",
            "--inplace",
            "--stats=0",
            "--drive-skip-shortcuts",
            "--drive-skip-gdocs",
            "--drive-import-formats=",
        ]);
        self.read_command(command, None, 0, &mut io::sink(), TRANSFER_TIMEOUT)
            .await
            .map_err(unconfirmed)?;
        let rows = self
            .relay_rows(remote, Some(id))
            .await
            .map_err(unconfirmed)?;
        let mut matches = rows.iter().filter(|row| row.name == name);
        let uploaded = matches.next().ok_or(UNCERTAIN)?;
        if matches.next().is_some()
            || uploaded.is_dir
            || !valid_id(&uploaded.id)
            || u64::try_from(uploaded.size).ok() != Some(size)
            || !uploaded
                .hashes
                .get("sha256")
                .is_some_and(|hash| hash.eq_ignore_ascii_case(&digest))
        {
            return Err(UNCERTAIN);
        }
        // Use the same scoped selector again before reporting an upload to this path.
        if self
            .relay_destination(remote, folder)
            .await
            .map_err(unconfirmed)?
            != id
        {
            return Err(UNCERTAIN);
        }
        Ok(json!({"uploaded": name}))
    }

    async fn check_copy_name(
        &mut self,
        remote: &str,
        id: &str,
        name: &str,
    ) -> Result<(), &'static str> {
        if self
            .relay_rows(remote, Some(id))
            .await?
            .iter()
            .any(|row| row.name == name)
        {
            return Err(COLLISION);
        }
        Ok(())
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
        self.read_command(
            command,
            None,
            MAX_METADATA,
            &mut bytes,
            Duration::from_secs(30),
        )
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
        // Inherited filters, dry-run, metadata and transforms must not change the
        // reviewed operation. rclone still loads the user's selected config file.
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
