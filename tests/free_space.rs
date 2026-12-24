use pairfinder_core::free_space::{Monitor, Reading, Status};

const DAY: u64 = 86_400;
const GB: u64 = 1_000_000_000;

#[test]
fn low_space_warning_starts_below_reserve() {
    let mut monitor = Monitor::new(10 * GB);
    let reading = |free| Reading {
        at: DAY,
        capacity: 100 * GB,
        free,
    };
    monitor.record("disk", reading(10 * GB)).unwrap();
    assert_eq!(monitor.status("disk", DAY), Status::Normal);
    monitor.record("disk", reading(10 * GB - 1)).unwrap();
    assert_eq!(monitor.status("disk", DAY), Status::Low);
}

#[test]
fn sustained_decline_forecasts_reserve_with_evidence() {
    let mut monitor = Monitor::new(10 * GB);
    for day in 0..=7 {
        monitor
            .record(
                "disk",
                Reading {
                    at: day * DAY,
                    capacity: 100 * GB,
                    free: (30 - 2 * day) * GB,
                },
            )
            .unwrap();
    }
    assert_eq!(
        monitor.status("disk", 7 * DAY),
        Status::Forecast {
            interval: 7 * DAY,
            consumed: 14 * GB,
            seconds_to_reserve: 3 * DAY
        }
    );
}

#[test]
fn settings_and_history_survive_a_session() {
    let mut monitor = Monitor::new(10 * GB);
    monitor
        .record(
            "disk",
            Reading {
                at: DAY,
                capacity: 100 * GB,
                free: 9 * GB,
            },
        )
        .unwrap();
    monitor.snooze_until(3 * DAY);
    let mut saved = Vec::new();
    monitor.save(&mut saved).unwrap();
    let mut restored = Monitor::load(saved.as_slice()).unwrap();
    assert_eq!(restored.status("disk", 2 * DAY), Status::Snoozed);
    assert_eq!(restored.status("disk", 3 * DAY), Status::Low);
    restored.set_enabled(false);
    let mut saved = Vec::new();
    restored.save(&mut saved).unwrap();
    assert_eq!(
        Monitor::load(saved.as_slice())
            .unwrap()
            .status("disk", 3 * DAY),
        Status::Disabled
    );
}

#[test]
fn removal_invalidates_reading_and_remount_can_start_a_new_baseline() {
    let mut monitor = Monitor::new(10 * GB);
    monitor
        .record(
            "disk",
            Reading {
                at: DAY,
                capacity: 100 * GB,
                free: 9 * GB,
            },
        )
        .unwrap();
    monitor.volume_unavailable("disk");
    assert_eq!(monitor.status("disk", DAY), Status::Unavailable);
    monitor
        .record(
            "disk",
            Reading {
                at: 2 * DAY,
                capacity: 100 * GB,
                free: 20 * GB,
            },
        )
        .unwrap();
    assert_eq!(monitor.status("disk", 2 * DAY), Status::Normal);
}

#[test]
fn sparse_stale_volatile_and_rebounding_readings_suppress_forecasts() {
    let mut monitor = Monitor::new(10 * GB);
    let reading = |day, free| Reading {
        at: day * DAY,
        capacity: 100 * GB,
        free: free * GB,
    };
    monitor.record("sparse", reading(0, 30)).unwrap();
    monitor.record("sparse", reading(7, 16)).unwrap();
    assert_eq!(monitor.status("sparse", 7 * DAY), Status::Normal);
    for (day, free) in [(0, 30), (1, 29), (2, 28), (3, 17), (4, 16)] {
        monitor.record("volatile", reading(day, free)).unwrap();
    }
    assert_eq!(monitor.status("volatile", 4 * DAY), Status::Normal);
    for (day, free) in [(0, 30), (1, 28), (2, 26), (3, 27)] {
        monitor.record("rebound", reading(day, free)).unwrap();
    }
    assert_eq!(monitor.status("rebound", 3 * DAY), Status::Normal);
    assert_eq!(monitor.status("rebound", 6 * DAY), Status::Unavailable);
}

#[test]
fn capacity_changes_and_clear_history_reset_the_baseline() {
    let mut monitor = Monitor::new(10 * GB);
    for day in 0..=3 {
        monitor
            .record(
                "disk",
                Reading {
                    at: day * DAY,
                    capacity: 100 * GB,
                    free: (30 - 2 * day) * GB,
                },
            )
            .unwrap();
    }
    assert!(matches!(
        monitor.status("disk", 3 * DAY),
        Status::Forecast { .. }
    ));
    monitor
        .record(
            "disk",
            Reading {
                at: 4 * DAY,
                capacity: 200 * GB,
                free: 22 * GB,
            },
        )
        .unwrap();
    assert_eq!(monitor.status("disk", 4 * DAY), Status::Normal);
    monitor.set_reserve(23 * GB);
    assert_eq!(monitor.status("disk", 4 * DAY), Status::Low);
    monitor.clear_history();
    assert_eq!(monitor.status("disk", 4 * DAY), Status::Unavailable);
    let mut saved = Vec::new();
    monitor.save(&mut saved).unwrap();
    assert_eq!(
        Monitor::load(saved.as_slice())
            .unwrap()
            .status("disk", 4 * DAY),
        Status::Unavailable
    );
}

#[test]
fn coalesces_repeated_readings_at_the_same_time() {
    let mut monitor = Monitor::new(10 * GB);
    monitor
        .record(
            "disk",
            Reading {
                at: DAY,
                capacity: 100 * GB,
                free: 20 * GB,
            },
        )
        .unwrap();
    monitor
        .record(
            "disk",
            Reading {
                at: DAY,
                capacity: 100 * GB,
                free: 9 * GB,
            },
        )
        .unwrap();
    assert_eq!(monitor.status("disk", DAY), Status::Low);
}

#[test]
fn refresh_bursts_preserve_evidence_and_show_the_latest_reading() {
    let mut monitor = Monitor::new(10 * GB);
    for day in 0..=6 {
        for offset in 0..300 {
            monitor
                .record_sample(
                    "disk",
                    Reading {
                        at: day * DAY + offset,
                        capacity: 100 * GB,
                        free: (30 - 2 * day) * GB,
                    },
                )
                .unwrap();
        }
    }
    assert_eq!(
        monitor.status("disk", 6 * DAY + 299),
        Status::Forecast {
            interval: 6 * DAY,
            consumed: 12 * GB,
            seconds_to_reserve: 4 * DAY,
        }
    );
    monitor
        .record_sample(
            "disk",
            Reading {
                at: 6 * DAY + 300,
                capacity: 100 * GB,
                free: 9 * GB,
            },
        )
        .unwrap();
    assert_eq!(monitor.status("disk", 6 * DAY + 300), Status::Low);
}

#[test]
fn a_fresh_reading_after_a_long_sleep_suppresses_the_old_forecast() {
    let mut monitor = Monitor::new(10 * GB);
    for (day, free) in [(0, 30), (1, 28), (2, 26), (5, 20)] {
        monitor
            .record_sample(
                "disk",
                Reading {
                    at: day * DAY,
                    capacity: 100 * GB,
                    free: free * GB,
                },
            )
            .unwrap();
        if day == 2 {
            assert!(matches!(
                monitor.status("disk", 2 * DAY),
                Status::Forecast { .. }
            ));
            assert_eq!(monitor.status("disk", 5 * DAY), Status::Unavailable);
        }
    }
    assert_eq!(monitor.status("disk", 5 * DAY), Status::Normal);
}
