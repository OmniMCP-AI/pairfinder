use pairfinder_core::free_space::{Monitor, Reading, Status};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::env;
use std::fs::{self, OpenOptions};
use std::io::{self, Read, Write};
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
    // Read the request before acquiring the state lock.
    let batch = if args[2] == "batch" {
        let input = io::stdin().lock().take(65_537);
        Some(serde_json::from_reader::<_, Batch>(input).map_err(io::Error::other)?)
    } else {
        None
    };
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
    if let Some(batch) = batch {
        let now = number(3)?;
        let volumes = batch.apply(&mut monitor, now)?;
        save(path, &monitor)?;
        println!(
            "{}",
            serde_json::json!({ "reserve": monitor.reserve(), "volumes": volumes })
        );
        return Ok(());
    }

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
        "unavailable" => monitor.volume_unavailable(&args[3]),
        action => apply_action(&mut monitor, action, || number(5))?,
    }
    save(path, &monitor)?;
    let notice = Notice::from(monitor.status(&args[3], now));
    if args.last().is_some_and(|arg| arg == "--json") {
        println!(
            "{}",
            serde_json::to_string(&notice).map_err(io::Error::other)?
        );
    } else {
        println!("{}", notice.message);
    }
    Ok(())
}

#[derive(Deserialize)]
struct Batch {
    observations: BTreeMap<String, Option<Counters>>,
    #[serde(default)]
    reset: Vec<String>,
    action: Option<String>,
    value: Option<u64>,
}

#[derive(Deserialize)]
struct Counters {
    capacity: u64,
    free: u64,
}

impl Batch {
    fn apply(self, monitor: &mut Monitor, now: u64) -> io::Result<BTreeMap<String, Notice>> {
        monitor.retain_volumes(|id| self.observations.contains_key(id));
        for id in self.reset {
            monitor.volume_unavailable(&id);
        }
        for (id, counters) in &self.observations {
            if let Some(counters) = counters {
                monitor.record_sample(
                    id,
                    Reading {
                        at: now,
                        capacity: counters.capacity,
                        free: counters.free,
                    },
                )?;
            } else {
                monitor.volume_unavailable(id);
            }
        }
        if let Some(action) = self.action {
            apply_action(monitor, &action, || {
                self.value.ok_or_else(|| io::Error::other("invalid number"))
            })?;
        }
        Ok(self
            .observations
            .into_keys()
            .map(|id| {
                let notice = Notice::from(monitor.status(&id, now));
                (id, notice)
            })
            .collect())
    }
}

fn apply_action(
    monitor: &mut Monitor,
    action: &str,
    value: impl FnOnce() -> io::Result<u64>,
) -> io::Result<()> {
    match action {
        "reserve" => monitor.set_reserve(value()?),
        "snooze" => monitor.snooze_until(value()?),
        "disable" => monitor.set_enabled(false),
        "enable" => monitor.set_enabled(true),
        "clear" => monitor.clear_history(),
        _ => return Err(io::Error::other("unknown action")),
    }
    Ok(())
}

fn save(path: &Path, monitor: &Monitor) -> io::Result<()> {
    let parent = path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or(Path::new("."));
    let mut temp = tempfile::NamedTempFile::new_in(parent)?;
    monitor.save(&mut temp)?;
    temp.flush()?;
    temp.persist(path).map_err(|error| error.error)?;
    Ok(())
}

#[derive(Serialize)]
struct Notice {
    warning: bool,
    message: String,
}

impl From<Status> for Notice {
    fn from(status: Status) -> Self {
        let (warning, message) = match status {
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
        Self { warning, message }
    }
}
