# Safe Delete and Recovery

The Unix recovery API moves regular files and folders into a dedicated, existing,
user-selected owner-only directory on the same volume. It records the original
absolute path before moving and can enumerate and restore items after restart.
Restore takes an explicit destination and refuses existing entries, including
symlinks. Same-volume moves keep using disk space for the recovered items.
The CLI exposes single-item moves, listing and restore. In the
[macOS prototype](../prototypes/mac-shell/README.md), select files or folders
to move them or several records to restore their original locations. The app
shows per-item results and can stop after the active item. Restore a conflicted
record individually to choose a different destination.
On macOS, the native selection uses `move-reviewed` to check the item's device,
inode, type and birth time again before moving. A path observed to contain a
replacement requires a new review. In-place edits keep the same identity.

The [Windows prototype](../prototypes/windows-shell/README.md) provides its own
per-user NTFS Recovery store and restores individual files through the Windows
shell. It supports regular local files on the same drive as the store.

## CLI on macOS and Linux

Create a dedicated private directory on the same volume as the files. From the
repository root, build the adapter and use absolute paths.

```sh
cargo build --bin pairfinder-recovery
recovery="$HOME/.pairfinder-recovery"
mkdir -m 700 "$recovery"
target/debug/pairfinder-recovery "$recovery" move "$HOME/Documents/report.txt"
target/debug/pairfinder-recovery "$recovery" list
id='replace-with-id-from-move-or-list'
target/debug/pairfinder-recovery "$recovery" restore "$id" "$HOME/Documents/report.txt"
```

Replace the example ID with the ID returned by `move` or shown by `list`.
If the destination exists, retry the restore with an alternate, unoccupied
path. If the Recovery directory is unavailable for a move, choose another
protected same-volume directory or cancel. Use the same dedicated directory to
find the item again, including after restarting PairFinder.

Each successful command writes one JSON value to standard output and exits
with status 0. Move and restore return an object with an `id`. List returns an
array of objects with an `id` and `status`. A `ready` entry has an
`original_path` and adds `original_path_bytes` with exact path bytes
when the path is not valid UTF-8. A `damaged` entry has an `error`.
Errors go to standard error. Status 2 means a rename occurred but verification
or syncing failed. The diagnostic gives the recovery ID and known locations.
Inspect those locations before retrying. Other errors exit with status 1.

## Filesystem requirements

Folders move as one directory entry, without walking or copying their contents.
Before a folder move or restore, PairFinder checks the OS mount table for a
mount at or below the source. It also refuses paths that overlap Recovery or
the app's protected storage. Keep mount configuration stable while operating.
[macOS mount table](https://developer.apple.com/library/archive/documentation/System/Conceptual/ManPages_iPhoneOS/man2/getfsstat.2.html)
[Linux mount table](https://man7.org/linux/man-pages/man5/proc_pid_mountinfo.5.html)

The caller must authorize paths and protect path ancestors and the recovery area
against concurrent renames or modification. On macOS, choose a directory without
an extended ACL. Recovery checks the owner and mode and rejects directories with
an extended ACL because it can grant access independently of mode bits. File and
directory descriptors and exclusive rename prevent destination replacement, but
cannot make an inode check and rename of the source name one atomic operation.
If another process swaps an entry during a move or restore, the wrong entry may
be moved. An identity mismatch is reported after the rename and the moved entry
is left in place for manual inspection. Another same-user process can still
change files through open handles or interfere between checks. Recovery is not a
backup. No automatic rollback attempts to overwrite a name after an ambiguous
outcome.

Records are synced before the move; an error or interruption can leave an empty
record or an item in recovery even when the call reports failure. Inspect the
recovery directory and original destination before retrying. The API does not
remove empty records. Durability depends on filesystem support for directory
sync and atomic exclusive rename. Missing volumes, access failures and full
filesystems return errors; callers must offer another protected same-volume
destination or cancellation and communicate ambiguous outcomes.

Local tests confirmed source preservation when using a missing or unprotected
Recovery directory and when a journal write fails. A disposable disk-image
check also exercised a different-volume Recovery directory before and after
detaching the volume. A separate test filled a disposable HFS+ image and verified
that Recovery reported the full destination and left the source intact. A mounted
image inside a selected folder blocked Safe Delete until the image was detached.

Enumeration uses the open recovery directory and reports damaged records
individually alongside healthy records. Names outside the recovery ID pattern
are ignored. Before enumeration and mutations the API checks whether the chosen
path still names the open directory and whether that directory is still private.
It checks again after renames. These checks cannot prevent a concurrent
relocation between checks. A relocated directory may no longer be at its last
known path.
