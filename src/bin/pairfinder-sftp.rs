#[cfg(not(unix))]
fn main() {
    eprintln!("SSH browsing requires OpenSSH on Unix.");
    std::process::exit(1);
}

#[cfg(unix)]
fn main() {
    sftp_browser::run();
}

#[cfg(unix)]
mod download_stage;
#[cfg(unix)]
mod local_destination;

#[cfg(unix)]
#[path = "sftp_browser/mod.rs"]
mod sftp_browser;
