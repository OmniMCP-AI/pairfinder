use pairfinder_core::free_space::{Monitor, Reading, Status};
use std::env;
use std::fs::{self, OpenOptions};
use std::io::{self, Write};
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
    let temp = path.with_extension(format!("tmp-{}", std::process::id()));
    let result = (|| {
        let mut file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&temp)?;
        monitor.save(&mut file)?;
        file.flush()?;
        fs::rename(&temp, path)
    })();
    if result.is_err() {
        let _ = fs::remove_file(&temp);
    }
    result?;
    match monitor.status(&args[3], now) {
        Status::Unavailable => println!("No recent reading"),
        Status::Disabled => println!("Monitoring disabled"),
        Status::Snoozed => println!("Alerts snoozed"),
        Status::Normal => println!("No low-space warning"),
        Status::Low => println!("Free space is at or below your reserve"),
        Status::Forecast {
            interval,
            consumed,
            seconds_to_reserve,
        } => println!(
            "{:.1} GB consumed in {:.1} days; reserve reached in about {:.1} days",
            consumed as f64 / 1e9,
            interval as f64 / 86400.0,
            seconds_to_reserve as f64 / 86400.0
        ),
    }
    Ok(())
}
