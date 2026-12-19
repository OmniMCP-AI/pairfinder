# Free-space monitor core

`free_space::Monitor` accepts timestamped volume counters from the platform shell. Volume IDs
must be stable across remounts; timestamps are Unix seconds. Sampling must use local volume
counters off the UI thread, without walking the filesystem. Call `volume_unavailable` when a
volume is removed or a counter cannot be read, and take a fresh reading after wake. The shell
owns scheduling and must avoid filling the 256-reading limit with bursts.

The monitor holds at most 32 volumes and 256 samples per volume. Capacity changes reset that
volume's baseline. A forecast needs at least three readings spanning two days, no gap over two
days, a reading no more than two days old, no rebound, and no interval consuming more than
three times the overall average rate. It uses at most seven days of history and returns observed
duration, net consumption and estimated seconds to the reserve. These conservative thresholds
are heuristics, not a guarantee. A low-reserve reading takes precedence over a forecast.

`save` and `load` serialize settings and history to a caller-provided stream; the app must store
this in its own local data directory and replace it safely. They do not access user files.
The shell must provide controls, coalesce repeat notices, and connect Review to an authorized
planning flow. This core alone does not sample volumes or issue notifications.

For a standalone macOS prototype, build `pairfinder-space` with Cargo, then run:

```sh
swiftc -parse-as-library prototypes/mac-shell/FreeSpaceMonitor/main.swift -o /tmp/pairfinder-free-space
/tmp/pairfinder-free-space
```

Launch it from the repository root, or set `PAIRFINDER_SPACE` to the built executable. It samples
the startup volume at launch, hourly and after wake, writes state under Application Support, and
provides reserve, snooze, disable and clear controls. This separate window does not yet integrate
with the main shell, enumerate other local volumes, produce system notifications, offer Review,
or sample after file operations. State updates are serialized across windows and processes using
an app-owned lock file; the file remains beside the state so all instances use the same lock.
