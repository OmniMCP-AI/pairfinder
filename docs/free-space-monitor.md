# Free-space monitor core

`free_space::Monitor` accepts timestamped volume counters from the platform shell. Volume IDs
must be stable across remounts; timestamps are Unix seconds. Sampling must use local volume
counters off the UI thread, without walking the filesystem. Call `volume_unavailable` when a
volume is removed or a counter cannot be read, and take a fresh reading after wake. The shell
owns scheduling and must avoid filling the 256-reading limit with bursts.

The monitor holds at most 32 volumes and 256 samples per volume. Capacity changes reset that
volume's baseline. A forecast needs at least three readings spanning two days, no gap over two
days, a reading no more than two days old, no rebound, no two-day plateau before the latest
reading, and no interval consuming more than three times the overall average rate. It uses at
most seven days of history and returns observed duration, net consumption and estimated seconds
to the reserve. These conservative thresholds
are heuristics, not a guarantee. A low-reserve reading takes precedence over a forecast.

`save` and `load` serialize settings and history to a caller-provided stream; the app must store
this in its own local data directory and replace it safely. They do not access user files.
The shell must provide controls, coalesce repeat notices, and connect Review to an authorized
planning flow. This core alone does not sample volumes or issue notifications.

Build `pairfinder-space` with Cargo and run the macOS shell from the repository root, or set
`PAIRFINDER_SPACE` to the built executable. The app samples the startup volume and any volumes you choose through **Add Volume** at launch,
hourly, after wake, on mount changes and after file operations. Additional choices are limited
to mounted, visible local volumes that macOS identifies by UUID. Your selections persist across
launches. An unavailable volume stays in the picker so you can reconnect or remove it. An
observed detach, a failed counter read, a capacity change or removal from the picker clears that
volume's previous readings.

To measure growth in one folder, open Disk Usage and choose **Scan & Remember**.
A later complete scan of that folder compares allocated and logical bytes with
the saved baseline. **Child Folder Changes** compares matching immediate
subfolders from the two complete scans. New, missing, replaced and hard-linked
subfolders receive a status without a byte estimate. Use **Clear Scan History**
in Disk Usage to forget those folder baselines.
If Disk Usage detects changes to the selected folder or its immediate entries during the scan,
it skips saving or comparing a growth baseline because the totals may include paths that moved away.

When space needs attention, the browser shows a single notice for the monitored volumes.
**Review Free Space** opens the Free Space window with a warned volume selected. The window
shows each volume's available space, warning and forecast evidence. Reserve, snooze, alert enablement
and clear history apply to all monitored volumes. The app stores history locally under
Application Support. Windows share one monitor and combine refreshes during a request. The
history keeps the latest observation per hour, and the state adapter saves all volume readings
in one update under an app-owned lock file.

**Review a Folder** opens a no-write Spring Cleaning preview for a folder you select. To measure
the net free-space change, record a baseline, then refresh after the operation you want to check.
Free Space shows the exact available bytes for both readings and the change between them.
Both readings must refer to the same volume and capacity. The delta includes background volume
activity. A same-volume move into Recovery leaves the file on that volume and is credited with
no reclaimed space. Measurement baselines are held for the app session and clear with the
corresponding volume's history.

Enable **Remember the last review on each volume** to see a previously reviewed folder alongside
a warning. The monitor remembers the most recent completed review launched from its window for
each volume. It checks that the folder remains accessible, has the same identity and is still
on the warned volume. A missing or replaced folder leaves the generic **Review a Folder** action
available. **Dismiss Suggestion** persists for that folder and volume across relaunch. Review
always asks you to choose a folder and uses that selection for the scan. Turn the setting off or
clear history to forget these suggestions and dismissals.

Open **Cleanup Advice** from the Spring Cleaning preview launched by **Review a Folder** or
**Review Folder Growth**. A completed Disk Usage comparison shows the folder's measured growth
when available. **Verify Exact Duplicates** checks file contents within the same reviewed scope.
You can remember which paths to keep or dismiss those suggestions. If you know you can get
another copy, choose **I Can Replace This File** to use that information in the recommendation.
This choice applies to the file revision you reviewed. A new review of an edited or replaced
file needs fresh confirmation. Use **Forget Choices for This Folder** to reset these choices.

Select candidates and choose **Measure Free Space Baseline** to record a reading alongside their
estimated logical size. After you act, return to Free Space and use **Measure After Cleanup**.
The comparison keeps the baseline and follow-up readings alongside the estimate until you measure
again or clear the baseline. Choose the same-volume Recovery option when applicable to show that
those file contents still occupy space on the source volume, even when the free-space reading changes.

On a disposable APFS volume, a low-reserve warning left the reviewed folder
and Recovery untouched. Moving an 8,388,608-byte logical candidate into
PairFinder Recovery raised the observed free count from 258,461,696 to
258,465,792 bytes. The comparison treated the candidate as retained in
same-volume Recovery, and restoring it returned the original bytes. The
original folder approval became invalid when a different directory replaced
the folder at the same path.
