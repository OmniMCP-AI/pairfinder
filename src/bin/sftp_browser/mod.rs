use futures_util::StreamExt;
use openssh_sftp_client::{error::SftpErrorKind, metadata::MetaData, Error, Sftp};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::ffi::OsStr;
use std::future::Future;
use std::io::{self, BufRead, Read, Write};
use std::os::unix::ffi::OsStrExt;
use std::path::Path;
use std::process::Stdio;
use std::time::{Duration, Instant};
use tokio::io::AsyncReadExt;
use tokio::process::{Child, ChildStderr, Command};
use tokio::signal::unix::{signal, SignalKind};
use tokio::sync::{mpsc, oneshot};
use tokio::task::JoinHandle;
use tokio::time::timeout;

mod download;
#[cfg(test)]
use download::download;
use download::{download_into, selected_file, DownloadTarget};
mod upload;
use upload::{Upload, UploadActivity, UploadPreview, UploadReport};

#[cfg(test)]
mod tests;

const MAX_PATH: usize = 4096;
const MAX_REQUEST: usize = 128 * 1024;
const TIMELIMIT: Duration = Duration::from_secs(30);
const CONNECTION_ERROR: &str = "The SSH connection failed or closed.";

#[derive(Serialize)]
struct Entry {
    name: Vec<u8>,
    kind: &'static str,
    #[serde(skip)]
    metadata: MetaData,
}

#[derive(Serialize)]
struct Listing {
    path: Vec<u8>,
    entries: Vec<Entry>,
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
enum Reply<'a> {
    Listing(&'a Listing),
    Transfer(Transfer),
    TransferProgress(TransferProgress),
    DownloadPreview(Option<DownloadPreview>),
    UploadPreview(UploadPreview<'a>),
    Uploading(&'a [u8]),
    UploadResult(UploadReport),
    Error(&'static str),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
enum Transfer {
    Downloading,
    Downloaded,
    Uploaded,
    Skipped,
}

#[derive(Serialize)]
struct TransferProgress {
    copied_bytes: u64,
    total_bytes: u64,
}

struct ProgressReporter<F> {
    total: u64,
    next_update: Instant,
    emit: F,
}

impl<F: Fn(TransferProgress) -> io::Result<()>> ProgressReporter<F> {
    fn new(total: u64, emit: F) -> Self {
        Self {
            total,
            next_update: Instant::now(),
            emit,
        }
    }

    fn copied(&mut self, bytes: u64) -> Result<(), &'static str> {
        let now = Instant::now();
        // Report the first chunk promptly, then limit pipe and UI updates.
        // Reaching the advertised size only counts after EOF confirms it.
        if bytes < self.total && now >= self.next_update {
            self.report(bytes)?;
            self.next_update = now + Duration::from_millis(200);
        }
        Ok(())
    }

    fn finished_copy(&self) -> Result<(), &'static str> {
        self.report(self.total)
    }

    fn report(&self, copied_bytes: u64) -> Result<(), &'static str> {
        (self.emit)(TransferProgress {
            copied_bytes,
            total_bytes: self.total,
        })
        .map_err(|_| "The SSH browser closed.")
    }
}

#[derive(Deserialize)]
#[serde(untagged)]
enum Request {
    Browse(Vec<u8>),
    Download {
        download: DownloadRequest,
    },
    ReviewDownload {
        review_download: DownloadRequest,
    },
    ConfirmDownload {
        confirm_download: bool,
    },
    PrepareUpload {
        prepare_upload: PrepareUpload,
    },
    Upload {
        upload: bool,
        #[serde(default)]
        progress: bool,
    },
}

#[derive(Deserialize)]
struct PrepareUpload {
    directory: Vec<u8>,
    source: Vec<u8>,
}

#[derive(Deserialize)]
struct DownloadRequest {
    directory: Vec<u8>,
    name: Vec<u8>,
    folder: Vec<u8>,
    protected: Vec<Vec<u8>>,
    #[serde(default)]
    progress: bool,
}

struct DownloadReview {
    request: DownloadRequest,
    target: DownloadTarget,
}

#[derive(Serialize)]
struct DownloadPreview {
    directory: Vec<u8>,
    name: Vec<u8>,
    destination: Vec<u8>,
}

#[tokio::main(flavor = "current_thread")]
pub(super) async fn run() {
    let args: Vec<_> = std::env::args_os().skip(1).collect();
    let result = match args.as_slice() {
        [alias] => run_for_login(alias, None).await,
        [alias, account] => run_for_login(alias, Some(account)).await,
        _ => Err("Enter one OpenSSH host alias and an optional account."),
    };
    if let Err(message) = result {
        let _ = send(Reply::Error(message));
    }
}

async fn run_for_login(alias: &OsStr, account: Option<&OsStr>) -> Result<(), &'static str> {
    let alias = alias.to_str().ok_or("The OpenSSH host alias is invalid.")?;
    let account = account
        .map(|value| value.to_str().ok_or("The OpenSSH account is invalid."))
        .transpose()?;
    run_session(ssh_command(alias, account)?).await
}

fn valid_login_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 255
        && !name.starts_with('-')
        && name
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || b"._-".contains(&byte))
}

fn ssh_command(alias: &str, account: Option<&str>) -> Result<Command, &'static str> {
    if !valid_login_name(alias) {
        return Err(
            "Use an OpenSSH host alias containing letters, numbers, dots, underscores or hyphens.",
        );
    }
    if account.is_some_and(|name| !valid_login_name(name)) {
        return Err(
            "Use an OpenSSH account containing letters, numbers, dots, underscores or hyphens.",
        );
    }
    let mut command = Command::new("/usr/bin/ssh");
    if let Some(account) = account {
        command.args(["-l", account]);
    }
    command.args([
        "-T",
        "-s",
        "-S",
        "none",
        "-o",
        "BatchMode=yes",
        "-o",
        "StrictHostKeyChecking=yes",
        "-o",
        "NoHostAuthenticationForLocalhost=no",
        "-o",
        "VerifyHostKeyDNS=no",
        "-o",
        "UpdateHostKeys=no",
        "-o",
        "ClearAllForwardings=yes",
        "-o",
        "ForwardAgent=no",
        "-o",
        "ForwardX11=no",
        "-o",
        "Tunnel=no",
        "-o",
        "ForkAfterAuthentication=no",
        "-o",
        "PermitLocalCommand=no",
        "-o",
        "RemoteCommand=none",
        "-o",
        "StdinNull=no",
        "-o",
        "ConnectTimeout=10",
        "-o",
        "ServerAliveInterval=5",
        "-o",
        "ServerAliveCountMax=2",
        "--",
        alias,
        "sftp",
    ]);
    command.env("LC_ALL", "C");
    Ok(command)
}

struct Transport {
    child: Child,
    group: i32,
    diagnostics: Option<JoinHandle<&'static str>>,
}

impl Transport {
    fn spawn(mut command: Command) -> io::Result<Self> {
        let mut child = command
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true)
            .process_group(0)
            .spawn()?;
        let group = child.id().expect("new child has a process ID") as i32;
        let diagnostics = Some(tokio::spawn(read_diagnostics(child.stderr.take().unwrap())));
        Ok(Self {
            child,
            group,
            diagnostics,
        })
    }

    async fn connect(&mut self) -> Result<Sftp, Error> {
        Sftp::new(
            self.child.stdin.take().unwrap(),
            self.child.stdout.take().unwrap(),
            Default::default(),
        )
        .await
    }

    fn terminate_group(&mut self) {
        if self.group != 0 {
            // The child creates its own process group. Stop SSH and any attached proxy.
            unsafe { libc::kill(-self.group, libc::SIGKILL) };
            self.group = 0;
        }
    }

    async fn stop(&mut self) -> &'static str {
        self.terminate_group();
        let _ = self.child.wait().await;
        match self.diagnostics.take() {
            Some(mut diagnostics) => {
                match timeout(Duration::from_millis(250), &mut diagnostics).await {
                    Ok(Ok(message)) => message,
                    _ => {
                        diagnostics.abort();
                        CONNECTION_ERROR
                    }
                }
            }
            None => CONNECTION_ERROR,
        }
    }
}

impl Drop for Transport {
    fn drop(&mut self) {
        self.terminate_group();
    }
}

async fn read_diagnostics(mut stderr: ChildStderr) -> &'static str {
    let mut excerpt = Vec::new();
    let mut buffer = [0; 4096];
    let mut diagnosis = CONNECTION_ERROR;
    while let Ok(count @ 1..) = stderr.read(&mut buffer).await {
        excerpt.extend_from_slice(&buffer[..count]);
        let text = String::from_utf8_lossy(&excerpt);
        if text.contains("Host key verification failed")
            || text.contains("REMOTE HOST IDENTIFICATION HAS CHANGED")
        {
            diagnosis =
                "SSH couldn’t verify the host key. Verify the host through your OpenSSH setup.";
        } else if text.contains("Permission denied") && diagnosis == CONNECTION_ERROR {
            diagnosis =
                "SSH access was denied. Check authentication for the alias in your OpenSSH setup.";
        }
        // Retain a short overlap so an OpenSSH diagnostic can span reads.
        if excerpt.len() > 256 {
            excerpt.drain(..excerpt.len() - 256);
        }
    }
    diagnosis
}

async fn run_session(command: Command) -> Result<(), &'static str> {
    let (requests_tx, requests_rx) = mpsc::channel(1);
    let (disconnect_tx, mut disconnect) = oneshot::channel::<()>();
    // A plain thread avoids the async runtime waiting on a blocked stdin reader at shutdown.
    std::thread::spawn(move || {
        let stdin = io::stdin();
        let mut stdin = stdin.lock();
        loop {
            let mut line = Vec::new();
            let mut reader = (&mut stdin).take(MAX_REQUEST as u64);
            if reader.read_until(b'\n', &mut line).is_err() || line.last() != Some(&b'\n') {
                break;
            }
            let Ok(request) = serde_json::from_slice::<Request>(&line) else {
                break;
            };
            if requests_tx.try_send(request).is_err() {
                break;
            }
        }
        let _ = disconnect_tx.send(());
    });
    let mut terminate =
        signal(SignalKind::terminate()).map_err(|_| "Can’t monitor SSH cancellation.")?;
    let mut interrupt =
        signal(SignalKind::interrupt()).map_err(|_| "Can’t monitor SSH cancellation.")?;
    serve(command, requests_rx, async {
        tokio::select! {
            _ = &mut disconnect => {},
            _ = terminate.recv() => {},
            _ = interrupt.recv() => {},
        }
    })
    .await
}

async fn serve(
    command: Command,
    requests: mpsc::Receiver<Request>,
    stop: impl Future<Output = ()>,
) -> Result<(), &'static str> {
    let mut transport = Transport::spawn(command).map_err(|_| "Can’t start OpenSSH.")?;
    tokio::pin!(stop);
    let connection = tokio::select! {
        biased;
        _ = &mut stop => None,
        attempt = timeout(TIMELIMIT, transport.connect()) => Some(attempt),
    };
    let Some(connection) = connection else {
        transport.stop().await;
        return Ok(());
    };
    let sftp = match connection {
        Ok(Ok(sftp)) => sftp,
        Ok(Err(_)) => return Err(transport.stop().await),
        Err(_) => {
            transport.stop().await;
            return Err("The SSH connection timed out.");
        }
    };
    let mut diagnostics = transport.diagnostics.take().unwrap();
    let mut upload = UploadActivity::default();
    let result = tokio::select! {
        biased;
        _ = &mut stop => Ok(()),
        message = &mut diagnostics => Err(message.unwrap_or(CONNECTION_ERROR)),
        result = browse(&sftp, requests, &mut upload, send) => result,
    };
    let result = if upload.in_progress() {
        let _ = send(Reply::UploadResult(upload.finish(&sftp).await));
        Ok(())
    } else {
        result
    };
    transport.stop().await;
    diagnostics.abort();
    result
}

async fn browse(
    sftp: &Sftp,
    mut requests: mpsc::Receiver<Request>,
    activity: &mut UploadActivity,
    emit: impl Fn(Reply<'_>) -> io::Result<()>,
) -> Result<(), &'static str> {
    let mut current = None;
    let mut pending_upload = None;
    let mut pending_download: Option<DownloadReview> = None;
    let mut request = Request::Browse(b".".to_vec());
    loop {
        let download_review = pending_download.take();
        let reply = match request {
            Request::Browse(path) => {
                pending_upload = None;
                match timeout(TIMELIMIT, list(sftp, &path)).await {
                    Ok(Ok(listing)) => Reply::Listing(current.insert(listing)),
                    Ok(Err(error)) => Reply::Error(error),
                    Err(_) => return Err("The SSH directory request timed out."),
                }
            }
            Request::Download { download } => {
                pending_upload = None;
                match confirmed_download(sftp, current.as_ref(), download, &emit).await {
                    Ok(status) => Reply::Transfer(status),
                    Err(error) => Reply::Error(error),
                }
            }
            Request::ReviewDownload { review_download } => {
                pending_upload = None;
                match prepare_download(current.as_ref(), review_download) {
                    Ok(review) => {
                        let preview = DownloadPreview {
                            directory: review.request.directory.clone(),
                            name: review.request.name.clone(),
                            destination: review.target.destination.as_os_str().as_bytes().to_vec(),
                        };
                        pending_download = Some(review);
                        Reply::DownloadPreview(Some(preview))
                    }
                    Err(error) => Reply::Error(error),
                }
            }
            Request::ConfirmDownload {
                confirm_download: false,
            } => Reply::DownloadPreview(None),
            Request::ConfirmDownload {
                confirm_download: true,
            } => match (current.as_ref(), download_review) {
                (Some(listing), Some(review)) => {
                    match apply_download(sftp, listing, review, &emit).await {
                        Ok(status) => Reply::Transfer(status),
                        Err(error) => Reply::Error(error),
                    }
                }
                _ => Reply::Error("Review the source and destination before downloading."),
            },
            Request::PrepareUpload { prepare_upload } => {
                pending_upload = None;
                match Upload::prepare(
                    sftp,
                    current.as_ref(),
                    &prepare_upload.directory,
                    &prepare_upload.source,
                ) {
                    Ok(upload) => Reply::UploadPreview(pending_upload.insert(upload).preview()),
                    Err(error) => Reply::Error(error),
                }
            }
            Request::Upload { upload: false, .. } => {
                pending_upload = None;
                Reply::UploadResult(UploadReport {
                    transfer: None,
                    error: None,
                    stage: None,
                })
            }
            Request::Upload {
                upload: true,
                progress,
            } => match pending_upload.take() {
                Some(upload) => Reply::UploadResult(
                    activity
                        .run(
                            sftp,
                            upload,
                            |stage| emit(Reply::Uploading(stage.as_os_str().as_bytes())),
                            |update| emit_progress(&emit, progress, update),
                        )
                        .await,
                ),
                None => Reply::Error("Review the source and destination before uploading."),
            },
        };
        emit(reply).map_err(|_| "The SSH browser closed.")?;
        let Some(next) = requests.recv().await else {
            return Ok(());
        };
        request = next;
    }
}

async fn confirmed_download(
    sftp: &Sftp,
    listing: Option<&Listing>,
    request: DownloadRequest,
    emit: impl Fn(Reply<'_>) -> io::Result<()>,
) -> Result<Transfer, &'static str> {
    let review = prepare_download(listing, request)?;
    let listing = listing.ok_or("Select a file from the current SSH directory.")?;
    apply_download(sftp, listing, review, emit).await
}

fn prepare_download(
    listing: Option<&Listing>,
    request: DownloadRequest,
) -> Result<DownloadReview, &'static str> {
    let listing = listing
        .filter(|listing| listing.path == request.directory)
        .ok_or("Select a file from the current SSH directory.")?;
    selected_file(listing, &request.name)?;
    let local_path =
        |bytes: &[u8]| bytes.len() <= MAX_PATH && bytes.starts_with(b"/") && !bytes.contains(&0);
    if !local_path(&request.folder)
        || request.protected.len() > 4
        || request.protected.iter().any(|bytes| !local_path(bytes))
    {
        return Err("The selected local destination is invalid.");
    }
    let folder = Path::new(OsStr::from_bytes(&request.folder));
    let protected: Vec<_> = request
        .protected
        .iter()
        .map(|bytes| Path::new(OsStr::from_bytes(bytes)))
        .collect();
    let target = DownloadTarget::prepare(folder, &request.name, &protected)?;
    Ok(DownloadReview { request, target })
}

async fn apply_download(
    sftp: &Sftp,
    listing: &Listing,
    review: DownloadReview,
    emit: impl Fn(Reply<'_>) -> io::Result<()>,
) -> Result<Transfer, &'static str> {
    let DownloadReview { request, target } = review;
    download_into(
        sftp,
        listing,
        &request.name,
        target,
        || emit(Reply::Transfer(Transfer::Downloading)),
        |update| emit_progress(&emit, request.progress, update),
    )
    .await
}

// Each request opts in so previous clients still receive the original reply sequence.
fn emit_progress(
    emit: impl Fn(Reply<'_>) -> io::Result<()>,
    enabled: bool,
    update: TransferProgress,
) -> io::Result<()> {
    if enabled {
        emit(Reply::TransferProgress(update))?;
    }
    Ok(())
}

fn send(reply: Reply<'_>) -> io::Result<()> {
    let mut output = io::stdout().lock();
    serde_json::to_writer(&mut output, &reply)?;
    output.write_all(b"\n")?;
    output.flush()
}

async fn list(sftp: &Sftp, path: &[u8]) -> Result<Listing, &'static str> {
    if path.len() > MAX_PATH || path.contains(&0) || !(path == b"." || path.starts_with(b"/")) {
        return Err("The SSH directory path is invalid.");
    }
    let mut fs = sftp.fs();
    let path = fs
        .canonicalize(OsStr::from_bytes(path))
        .await
        .map_err(listing_error)?;
    let path = path.as_os_str().as_bytes();
    if path.len() > MAX_PATH || path.contains(&0) || !path.starts_with(b"/") {
        return Err("The SSH host returned an invalid directory path.");
    }
    let dir = fs
        .open_dir(OsStr::from_bytes(path))
        .await
        .map_err(listing_error)?;
    let mut stream = Box::pin(dir.read_dir());
    let mut entries = BTreeMap::new();
    let mut names_size = 0;
    while let Some(result) = stream.next().await {
        let entry = result.map_err(listing_error)?;
        let name = entry.filename().as_os_str().as_bytes();
        if !valid_leaf(name) {
            continue;
        }
        names_size += name.len();
        if entries.len() >= 10_000 || names_size > 512 * 1024 {
            return Err("The SSH directory is too large to display.");
        }
        let kind = match entry.file_type() {
            Some(kind) if kind.is_dir() => "directory",
            Some(kind) if kind.is_file() => "file",
            Some(kind) if kind.is_symlink() => "link",
            _ => "other",
        };
        entries.insert(name.to_vec(), (kind, entry.metadata()));
    }
    Ok(Listing {
        path: path.to_vec(),
        entries: entries
            .into_iter()
            .map(|(name, (kind, metadata))| Entry {
                name,
                kind,
                metadata,
            })
            .collect(),
    })
}

fn valid_leaf(name: &[u8]) -> bool {
    !name.is_empty() && name != b"." && name != b".." && !name.contains(&b'/') && !name.contains(&0)
}

fn listing_error(error: Error) -> &'static str {
    match error {
        Error::SftpError(SftpErrorKind::PermDenied, _) => {
            "Permission denied reading the SSH directory."
        }
        Error::SftpError(SftpErrorKind::NoSuchFile, _) => {
            "The SSH directory is no longer available."
        }
        _ => "Can’t read the SSH directory.",
    }
}

fn same_remote_file(before: MetaData, after: MetaData) -> bool {
    // Reading can update the access time. The available v3 attributes contain no inode.
    (
        before.file_type(),
        before.len(),
        before.modified(),
        before.permissions(),
        before.uid(),
        before.gid(),
    ) == (
        after.file_type(),
        after.len(),
        after.modified(),
        after.permissions(),
        after.uid(),
        after.gid(),
    )
}
