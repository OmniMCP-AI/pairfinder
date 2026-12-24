use serde::{Deserialize, Serialize};
use std::collections::{HashMap, VecDeque};
use std::io;

const DAY: u64 = 86_400;
const HOUR: u64 = 3_600;
const MAX_READINGS: usize = 256;
const MAX_VOLUMES: usize = 32;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct Reading {
    pub at: u64,
    pub capacity: u64,
    pub free: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Status {
    Unavailable,
    Disabled,
    Snoozed,
    Normal,
    Low,
    Forecast {
        interval: u64,
        consumed: u64,
        seconds_to_reserve: u64,
    },
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Monitor {
    reserve: u64,
    enabled: bool,
    snoozed_until: u64,
    volumes: HashMap<String, VecDeque<Reading>>,
}

impl Monitor {
    pub fn new(reserve: u64) -> Self {
        Self {
            reserve,
            enabled: true,
            snoozed_until: 0,
            volumes: HashMap::new(),
        }
    }

    pub fn reserve(&self) -> u64 {
        self.reserve
    }

    pub fn set_reserve(&mut self, reserve: u64) {
        self.reserve = reserve;
    }
    pub fn set_enabled(&mut self, enabled: bool) {
        self.enabled = enabled;
    }
    pub fn snooze_until(&mut self, at: u64) {
        self.snoozed_until = at;
    }
    pub fn clear_history(&mut self) {
        self.volumes.clear();
    }
    pub fn volume_unavailable(&mut self, volume: &str) {
        self.volumes.remove(volume);
    }

    pub fn retain_volumes(&mut self, mut selected: impl FnMut(&str) -> bool) {
        self.volumes.retain(|id, _| selected(id));
    }

    pub fn save(&self, writer: impl io::Write) -> io::Result<()> {
        serde_json::to_writer(writer, self).map_err(io::Error::other)
    }

    pub fn load(reader: impl io::Read) -> io::Result<Self> {
        let saved: Self =
            serde_json::from_reader(reader.take(1_000_001)).map_err(io::Error::other)?;
        if saved.volumes.len() > MAX_VOLUMES {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "volume limit exceeded",
            ));
        }
        let mut validated = Self::new(saved.reserve);
        validated.enabled = saved.enabled;
        validated.snoozed_until = saved.snoozed_until;
        for (volume, history) in saved.volumes {
            if history.is_empty() || history.len() > MAX_READINGS {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "invalid history",
                ));
            }
            let capacity = history[0].capacity;
            for reading in history {
                if reading.capacity != capacity {
                    return Err(io::Error::new(
                        io::ErrorKind::InvalidData,
                        "capacity changed in history",
                    ));
                }
                validated.record(&volume, reading)?;
            }
        }
        Ok(validated)
    }

    pub fn record(&mut self, volume: &str, reading: Reading) -> io::Result<()> {
        self.record_reading(volume, reading, false)
    }

    /// Keep the latest observation in each hour so refresh bursts cannot evict a week's evidence.
    /// Drop readings from after this observation if the clock has moved back.
    pub fn record_sample(&mut self, volume: &str, reading: Reading) -> io::Result<()> {
        self.record_reading(volume, reading, true)
    }

    fn record_reading(
        &mut self,
        volume: &str,
        reading: Reading,
        live_sample: bool,
    ) -> io::Result<()> {
        if volume.is_empty()
            || volume.len() > 1024
            || reading.capacity == 0
            || reading.free > reading.capacity
        {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "invalid volume reading",
            ));
        }
        if !self.volumes.contains_key(volume) && self.volumes.len() >= MAX_VOLUMES {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "volume limit reached",
            ));
        }
        let history = self.volumes.entry(volume.to_owned()).or_default();
        if live_sample {
            while history.back().is_some_and(|last| last.at > reading.at) {
                history.pop_back();
            }
        }
        if let Some(last) = history.back() {
            if reading.at < last.at {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidInput,
                    "reading must not be older",
                ));
            }
            if reading.capacity != last.capacity {
                history.clear();
            } else if reading.at == last.at || (live_sample && reading.at / HOUR == last.at / HOUR)
            {
                history.pop_back();
            }
        }
        history.push_back(reading);
        if history.len() > MAX_READINGS {
            history.pop_front();
        }
        Ok(())
    }

    pub fn status(&self, volume: &str, now: u64) -> Status {
        if !self.enabled {
            return Status::Disabled;
        }
        if now < self.snoozed_until {
            return Status::Snoozed;
        }
        let Some(history) = self.volumes.get(volume) else {
            return Status::Unavailable;
        };
        let Some(last) = history.back() else {
            return Status::Unavailable;
        };
        if now < last.at || now - last.at > 2 * DAY {
            return Status::Unavailable;
        }
        if last.free < self.reserve {
            return Status::Low;
        }
        let recent: Vec<_> = history
            .iter()
            .filter(|r| last.at - r.at <= 7 * DAY)
            .collect();
        if recent.len() < 3 {
            return Status::Normal;
        }
        let first = recent[0];
        let interval = last.at - first.at;
        if interval < 2 * DAY || first.free <= last.free {
            return Status::Normal;
        }
        if recent
            .iter()
            .any(|reading| last.at - reading.at >= 2 * DAY && reading.free == last.free)
        {
            return Status::Normal;
        }
        let consumed = first.free - last.free;
        for pair in recent.windows(2) {
            let elapsed = pair[1].at - pair[0].at;
            if elapsed > 2 * DAY || pair[1].free > pair[0].free {
                return Status::Normal;
            }
            let drop = pair[0].free - pair[1].free;
            if (drop as u128) * (interval as u128) > 3 * (consumed as u128) * (elapsed as u128) {
                return Status::Normal;
            }
        }
        let seconds = ((last.free - self.reserve) as u128 * interval as u128 / consumed as u128)
            .min(u64::MAX as u128) as u64;
        Status::Forecast {
            interval,
            consumed,
            seconds_to_reserve: seconds,
        }
    }
}
