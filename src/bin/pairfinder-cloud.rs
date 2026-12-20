#[cfg(unix)]
mod cloud_browser;
#[cfg(unix)]
mod download_stage;
#[cfg(unix)]
mod local_destination;

#[cfg(unix)]
fn main() {
    cloud_browser::run();
}

#[cfg(not(unix))]
fn main() {
    eprintln!("Google Drive browsing requires Unix.");
    std::process::exit(1);
}
