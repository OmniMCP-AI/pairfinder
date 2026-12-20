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

Build `pairfinder-space` with Cargo and run the macOS shell from the repository root, or set
`PAIRFINDER_SPACE` to the built executable. The app samples the startup volume at launch, hourly,
after wake and after file operations. The **Free Space** toolbar icon changes when the reserve
warning is active. Its window shows available space and exposes reserve, snooze, disable and clear
controls. The app stores history locally under Application Support. Windows share one monitor
and coalesce samples while a request is running. The state adapter serializes updates across app
instances using an app-owned lock file beside the state.

**Review a Folder** opens a no-write Spring Cleaning preview for a folder you select. To measure
the net free-space change, record a baseline, then refresh after the operation you want to check.
Both readings must refer to the same startup volume and capacity. The delta includes background
volume activity. A same-volume move into Recovery leaves the file on that volume and is credited
with no reclaimed space. The baseline is held in the open monitor window and clears with its history.

Enable **Remember the last folder reviewed here** to see that folder suggested alongside a
warning. The monitor remembers the most recent completed review launched from its window.
**Dismiss Suggestion** persists across relaunch. Review always asks you to choose a folder and
uses that selection for the scan. Turn the setting off or clear history to forget the suggestion.

Other volumes and system notifications remain open.
