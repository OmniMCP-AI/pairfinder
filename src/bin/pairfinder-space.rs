use pairfinder_core::free_space::{Monitor, Reading, Status};
use std::env;
use std::fs::{self, OpenOptions};
use std::io::{self, Write};
use std::os::fd::AsRawFd;
use std::path::Path;

fn main() {
    if let Err(error) = run() {
        eprintln!("{error}");
        std::process::exit(1);
    }
}

fn run() -> io::Result<()> {
    let args: Vec<String> = env::args().collect();
    if args.len() < 4 {
        return Err(io::Error::other("expected state path, action and volume"));
    }
    let path = Path::new(&args[1]);
    let mut lock_name = path.as_os_str().to_os_string();
    lock_name.push(".lock");
    let lock = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .open(lock_name)?;
    loop {
        if unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_EX) } == 0 {
            break;
        }
        let error = io::Error::last_os_error();
        if error.kind() != io::ErrorKind::Interrupted {
            return Err(error);
        }
    }
    let mut monitor = match fs::File::open(path) {
        Ok(file) => Monitor::load(file)?,
        Err(error) if error.kind() == io::ErrorKind::NotFound => Monitor::new(10_000_000_000),
        Err(error) => return Err(error),
    };
    let number = |index: usize| -> io::Result<u64> {
        args.get(index)
            .and_then(|s| s.parse().ok())
            .ok_or_else(|| io::Error::other("invalid number"))
    };
    let now = number(4)?;
    match args[2].as_str() {
        "sample" => monitor.record(
            &args[3],
            Reading {
                at: now,
                capacity: number(5)?,
                free: number(6)?,
            },
        )?,
        "reserve" => monitor.set_reserve(number(5)?),
        "snooze" => monitor.snooze_until(number(5)?),
        "disable" => monitor.set_enabled(false),
        "enable" => monitor.set_enabled(true),
        "clear" => monitor.clear_history(),
        "unavailable" => monitor.volume_unavailable(&args[3]),
        _ => return Err(io::Error::other("unknown action")),
    }
    let parent = path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or(Path::new("."));
    let mut temp = tempfile::NamedTempFile::new_in(parent)?;
    monitor.save(&mut temp)?;
    temp.flush()?;
    temp.persist(path).map_err(|error| error.error)?;
    let (warning, message) = match monitor.status(&args[3], now) {
        Status::Unavailable => (false, "No recent reading".into()),
        Status::Disabled => (false, "Monitoring disabled".into()),
        Status::Snoozed => (false, "Alerts snoozed".into()),
        Status::Normal => (false, "No low-space warning".into()),
        Status::Low => (true, "Free space is below your reserve".into()),
        Status::Forecast {
            interval,
            consumed,
            seconds_to_reserve,
        } => (
            true,
            format!(
                "{:.1} GB consumed in {:.1} days; reserve reached in about {:.1} days",
                consumed as f64 / 1e9,
                interval as f64 / 86400.0,
                seconds_to_reserve as f64 / 86400.0
            ),
        ),
    };
    if args.last().is_some_and(|arg| arg == "--json") {
        println!(
            "{}",
            serde_json::json!({ "warning": warning, "message": message })
        );
    } else {
        println!("{message}");
    }
    Ok(())
}
