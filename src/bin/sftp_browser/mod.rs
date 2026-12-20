use futures_util::StreamExt;
use openssh_sftp_client::{error::SftpErrorKind, Error, Sftp};
use serde::Serialize;
use std::collections::BTreeMap;
use std::ffi::OsStr;
use std::future::Future;
use std::io::{self, BufRead, Read, Write};
use std::os::unix::ffi::OsStrExt;
use std::process::Stdio;
use std::time::Duration;
use tokio::io::AsyncReadExt;
use tokio::process::{Child, ChildStderr, Command};
use tokio::signal::unix::{signal, SignalKind};
use tokio::sync::{mpsc, oneshot};
use tokio::task::JoinHandle;
use tokio::time::timeout;

#[cfg(test)]
mod tests;

const MAX_PATH: usize = 4096;
const TIMELIMIT: Duration = Duration::from_secs(30);
const CONNECTION_ERROR: &str = "The SSH connection failed or closed.";

#[derive(Serialize)]
struct Entry {
    name: Vec<u8>,
    kind: &'static str,
}

#[derive(Serialize)]
struct Listing {
    path: Vec<u8>,
    entries: Vec<Entry>,
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
enum Reply {
    Listing(Listing),
    Error(&'static str),
}

#[tokio::main(flavor = "current_thread")]
pub(super) async fn run() {
    let mut args = std::env::args_os().skip(1);
    let alias = args.next();
    let result = match alias.as_deref().and_then(OsStr::to_str) {
        Some(alias) if args.next().is_none() => match ssh_command(alias) {
            Ok(command) => run_session(command).await,
            Err(error) => Err(error),
        },
        _ => Err("Enter one OpenSSH host alias."),
    };
    if let Err(message) = result {
        let _ = send(Reply::Error(message));
    }
}

fn ssh_command(alias: &str) -> Result<Command, &'static str> {
    if alias.is_empty()
        || alias.len() > 255
        || alias.starts_with('-')
        || !alias
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || b"._-".contains(&byte))
    {
        return Err(
            "Use an OpenSSH host alias containing letters, numbers, dots, underscores or hyphens.",
        );
    }
    let mut command = Command::new("/usr/bin/ssh");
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
            let mut reader = (&mut stdin).take((MAX_PATH * 4 + 3) as u64);
            if reader.read_until(b'\n', &mut line).is_err() || line.last() != Some(&b'\n') {
                break;
            }
            let Ok(path) = serde_json::from_slice::<Vec<u8>>(&line) else {
                break;
            };
            if requests_tx.try_send(path).is_err() {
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
    requests: mpsc::Receiver<Vec<u8>>,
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
    let result = tokio::select! {
        biased;
        _ = &mut stop => Ok(()),
        message = &mut diagnostics => Err(message.unwrap_or(CONNECTION_ERROR)),
        result = browse(&sftp, requests) => result,
    };
    transport.stop().await;
    diagnostics.abort();
    result
}

async fn browse(sftp: &Sftp, mut requests: mpsc::Receiver<Vec<u8>>) -> Result<(), &'static str> {
    let mut path = b".".to_vec();
    loop {
        let reply = match timeout(TIMELIMIT, list(sftp, &path)).await {
            Ok(Ok(listing)) => Reply::Listing(listing),
            Ok(Err(error)) => Reply::Error(error),
            Err(_) => return Err("The SSH directory request timed out."),
        };
        send(reply).map_err(|_| "The SSH browser closed.")?;
        let Some(next) = requests.recv().await else {
            return Ok(());
        };
        path = next;
    }
}

fn send(reply: Reply) -> io::Result<()> {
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
        if name.is_empty()
            || name == b"."
            || name == b".."
            || name.contains(&b'/')
            || name.contains(&0)
        {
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
        entries.insert(name.to_vec(), kind);
    }
    Ok(Listing {
        path: path.to_vec(),
        entries: entries
            .into_iter()
            .map(|(name, kind)| Entry { name, kind })
            .collect(),
    })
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
