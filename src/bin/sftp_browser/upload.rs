use super::{
    same_remote_file, valid_leaf, Listing, ProgressReporter, Transfer, TransferProgress, MAX_PATH,
    TIMELIMIT,
};
use openssh_sftp_client::{
    error::SftpErrorKind,
    fs::Fs,
    metadata::{MetaData, MetaDataBuilder, Permissions},
    Error, Sftp,
};
use rustix::fs::{open, Mode, OFlags};
use serde::Serialize;
use std::{
    ffi::OsStr,
    fs::{self, File, Metadata},
    future::Future,
    io::{self, Read},
    os::unix::{ffi::OsStrExt, fs::MetadataExt},
    path::{Path, PathBuf},
    time::Duration,
};
use tokio::time::timeout;

const UNSUPPORTED: &str =
    "This SSH server doesn’t support uploading without replacing existing files.";
const SOURCE_CHANGED: &str = "The selected local file changed or is no longer a regular file.";
const DIRECTORY_CHANGED: &str = "The SSH destination directory moved or is unavailable.";
const STAGE_ERROR: &str = "Can’t prepare private staging in the SSH directory.";
const INTERRUPTED: &str = "The SSH upload stopped before publication.";
const PUBLISH_UNCERTAIN: &str =
    "The SSH upload stopped while publishing. Check the destination before trying again.";
const PAYLOAD: &str = "payload";
const CLEANUP_LIMIT: Duration = Duration::from_secs(2);

pub(super) struct Upload {
    source: PathBuf,
    snapshot: Metadata,
    destination: PathBuf,
}

#[derive(Serialize)]
pub(super) struct UploadPreview<'a> {
    source: &'a [u8],
    destination: &'a [u8],
}

impl Upload {
    pub(super) fn prepare(
        sftp: &Sftp,
        listing: Option<&Listing>,
        directory: &[u8],
        source: &[u8],
    ) -> Result<Self, &'static str> {
        let listing = listing
            .filter(|listing| listing.path == directory)
            .ok_or("Choose the current SSH directory for the upload.")?;
        if !sftp.support_hardlink() {
            return Err(UNSUPPORTED);
        }
        if source.len() > MAX_PATH || !source.starts_with(b"/") || source.contains(&0) {
            return Err("The selected local source is invalid.");
        }
        let source = Path::new(OsStr::from_bytes(source));
        let name = source
            .file_name()
            .filter(|name| valid_leaf(name.as_bytes()))
            .ok_or("Select one regular local file.")?;
        let snapshot = fs::symlink_metadata(source)
            .ok()
            .filter(Metadata::is_file)
            .ok_or("Select one regular local file.")?;
        let destination = Path::new(OsStr::from_bytes(&listing.path)).join(name);
        if destination.as_os_str().as_bytes().len() > MAX_PATH {
            return Err("The SSH destination path is too long.");
        }
        Ok(Self {
            source: source.to_owned(),
            snapshot,
            destination,
        })
    }

    pub(super) fn preview(&self) -> UploadPreview<'_> {
        UploadPreview {
            source: self.source.as_os_str().as_bytes(),
            destination: self.destination.as_os_str().as_bytes(),
        }
    }

    fn verify_source(&self, file: &File) -> Result<(), &'static str> {
        let handle = file.metadata().map_err(|_| SOURCE_CHANGED)?;
        let path = fs::symlink_metadata(&self.source).map_err(|_| SOURCE_CHANGED)?;
        if !same_file(&self.snapshot, &handle) || !same_file(&self.snapshot, &path) {
            return Err(SOURCE_CHANGED);
        }
        Ok(())
    }
}

#[derive(Default)]
pub(super) struct UploadActivity {
    stage: Option<PathBuf>,
    stage_created: bool,
    payload_requested: bool,
    publishing: bool,
    result: Option<Result<Transfer, &'static str>>,
}

#[derive(Serialize)]
pub(super) struct UploadReport {
    pub(super) transfer: Option<Transfer>,
    pub(super) error: Option<&'static str>,
    pub(super) stage: Option<Vec<u8>>,
}

impl UploadActivity {
    pub(super) fn in_progress(&self) -> bool {
        self.stage.is_some()
    }

    pub(super) async fn run(
        &mut self,
        sftp: &Sftp,
        upload: Upload,
        start: impl FnOnce(&Path) -> io::Result<()>,
        report: impl Fn(TransferProgress) -> io::Result<()>,
    ) -> UploadReport {
        self.result = Some(self.copy(sftp, upload, start, report).await);
        self.finish(sftp).await
    }

    pub(super) async fn finish(&mut self, sftp: &Sftp) -> UploadReport {
        let result = self.result.unwrap_or(Err(if self.publishing {
            PUBLISH_UNCERTAIN
        } else {
            INTERRUPTED
        }));
        if self.stage_created {
            // A live session can clean up after cancellation. If transport or
            // directory identity is uncertain, report the path for inspection.
            let stage = self.stage.as_deref().expect("created stage has a path");
            if timeout(CLEANUP_LIMIT, cleanup(sftp, stage, self.payload_requested))
                .await
                .is_ok_and(|result| result.is_ok())
            {
                self.stage = None;
            }
        }
        let report = UploadReport {
            transfer: result.ok(),
            error: result.err(),
            stage: self
                .stage
                .take()
                .map(|path| path.into_os_string().into_encoded_bytes()),
        };
        *self = Self::default();
        report
    }

    async fn copy(
        &mut self,
        sftp: &Sftp,
        upload: Upload,
        start: impl FnOnce(&Path) -> io::Result<()>,
        report: impl Fn(TransferProgress) -> io::Result<()>,
    ) -> Result<Transfer, &'static str> {
        let directory = upload.destination.parent().ok_or(DIRECTORY_CHANGED)?;
        let mut remote = sftp.fs();
        if request(remote.canonicalize(directory)).await? != directory {
            return Err(DIRECTORY_CHANGED);
        }
        if exists(&mut remote, &upload.destination).await? {
            return Ok(Transfer::Skipped);
        }
        let mut local = File::from(
            open(
                &upload.source,
                OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC,
                Mode::empty(),
            )
            .map_err(|_| SOURCE_CHANGED)?,
        );
        upload.verify_source(&local)?;

        let stage = stage_path(directory)?;
        if stage == upload.destination {
            return Err(STAGE_ERROR);
        }
        start(&stage).map_err(|_| "The SSH browser closed.")?;
        self.stage = Some(stage.clone());
        let mut builder = remote.dir_builder();
        builder.permissions(owner_permissions(true));
        match timeout(TIMELIMIT, builder.create(&stage)).await {
            Ok(Ok(())) => self.stage_created = true,
            Ok(Err(Error::SftpError(..))) => {
                self.stage = None;
                return Err(STAGE_ERROR);
            }
            _ => return Err(STAGE_ERROR),
        }
        check_stage(&mut remote, &stage).await?;

        let payload = stage.join(PAYLOAD);
        self.payload_requested = true;
        let mut handle = request(
            sftp.options()
                .read(true)
                .write(true)
                .create_new(true)
                .open(&payload),
        )
        .await?;
        let mut metadata = MetaDataBuilder::new();
        metadata.permissions(owner_permissions(false));
        request(handle.set_metadata(metadata.create())).await?;

        let expected = upload.snapshot.len();
        let mut progress = ProgressReporter::new(expected, report);
        let mut bytes = 0;
        let mut buffer = [0; 32 * 1024];
        loop {
            let count = local.read(&mut buffer).map_err(|_| SOURCE_CHANGED)?;
            if count == 0 {
                break;
            }
            bytes += count as u64;
            if bytes > expected {
                return Err(SOURCE_CHANGED);
            }
            request(handle.write_all(&buffer[..count])).await?;
            progress.copied(bytes)?;
        }
        if bytes != expected {
            return Err(SOURCE_CHANGED);
        }
        progress.finished_copy()?;
        if sftp.support_fsync() {
            request(handle.sync_all()).await?;
        }
        let staged = request(handle.metadata()).await?;
        if staged.len() != Some(bytes) || !private(&staged, false) {
            return Err("Can’t verify the staged SSH file.");
        }
        request(handle.close()).await?;
        check_stage(&mut remote, &stage).await?;
        if !same_remote_file(staged, request(remote.symlink_metadata(&payload)).await?) {
            return Err("The staged SSH file changed before publication.");
        }
        upload.verify_source(&local)?;

        // OpenSSH's hardlink extension atomically adds the final name. Its
        // underlying link operation refuses all existing destination entries.
        self.publishing = true;
        match timeout(TIMELIMIT, remote.hard_link(&payload, &upload.destination)).await {
            Ok(Ok(())) => Ok(Transfer::Uploaded),
            Ok(Err(Error::SftpError(..) | Error::UnsupportedExtension(_))) => {
                self.publishing = false;
                if exists(&mut remote, &upload.destination).await? {
                    Ok(Transfer::Skipped)
                } else {
                    Err("Can’t publish on this SSH filesystem without replacing existing files.")
                }
            }
            _ => Err(PUBLISH_UNCERTAIN),
        }
    }
}

async fn request<T>(operation: impl Future<Output = Result<T, Error>>) -> Result<T, &'static str> {
    timeout(TIMELIMIT, operation)
        .await
        .map_err(|_| "The SSH upload timed out.")?
        .map_err(|error| match error {
            Error::SftpError(SftpErrorKind::PermDenied, _) => {
                "Permission denied in the SSH directory."
            }
            _ => INTERRUPTED,
        })
}

async fn exists(remote: &mut Fs, path: &Path) -> Result<bool, &'static str> {
    match timeout(TIMELIMIT, remote.symlink_metadata(path)).await {
        Ok(Ok(_)) => Ok(true),
        Ok(Err(Error::SftpError(SftpErrorKind::NoSuchFile, _))) => Ok(false),
        Ok(Err(Error::SftpError(SftpErrorKind::PermDenied, _))) => {
            Err("Permission denied in the SSH directory.")
        }
        _ => Err("Can’t check the SSH destination."),
    }
}

fn stage_path(directory: &Path) -> Result<PathBuf, &'static str> {
    use std::fmt::Write;
    let mut random = [0_u8; 16];
    getrandom::fill(&mut random).map_err(|_| STAGE_ERROR)?;
    let mut name = String::from(".pairfinder-upload-");
    for byte in random {
        write!(name, "{byte:02x}").expect("writing to String cannot fail");
    }
    let path = directory.join(name);
    if path.join(PAYLOAD).as_os_str().as_bytes().len() > MAX_PATH {
        return Err("The SSH destination path is too long for staging.");
    }
    Ok(path)
}

fn owner_permissions(directory: bool) -> Permissions {
    let mut permissions = Permissions::new();
    permissions.set_read_by_owner(true);
    permissions.set_write_by_owner(true);
    permissions.set_execute_by_owner(directory);
    permissions
}

fn private(metadata: &MetaData, directory: bool) -> bool {
    metadata.file_type().is_some_and(|kind| {
        if directory {
            kind.is_dir()
        } else {
            kind.is_file()
        }
    }) && metadata.permissions() == Some(owner_permissions(directory))
}

async fn check_stage(remote: &mut Fs, stage: &Path) -> Result<(), &'static str> {
    if request(remote.canonicalize(stage)).await? != stage
        || !private(&request(remote.symlink_metadata(stage)).await?, true)
    {
        return Err(STAGE_ERROR);
    }
    Ok(())
}

async fn cleanup(sftp: &Sftp, stage: &Path, payload_requested: bool) -> Result<(), &'static str> {
    let mut remote = sftp.fs();
    check_stage(&mut remote, stage).await?;
    if payload_requested {
        match remote.remove_file(stage.join(PAYLOAD)).await {
            Ok(()) | Err(Error::SftpError(SftpErrorKind::NoSuchFile, _)) => {}
            Err(_) => return Err(STAGE_ERROR),
        }
    }
    remote.remove_dir(stage).await.map_err(|_| STAGE_ERROR)
}

fn same_file(before: &Metadata, after: &Metadata) -> bool {
    after.is_file()
        && (before.dev(), before.ino(), before.mode(), before.len())
            == (after.dev(), after.ino(), after.mode(), after.len())
        && (
            before.mtime(),
            before.mtime_nsec(),
            before.ctime(),
            before.ctime_nsec(),
        ) == (
            after.mtime(),
            after.mtime_nsec(),
            after.ctime(),
            after.ctime_nsec(),
        )
}
