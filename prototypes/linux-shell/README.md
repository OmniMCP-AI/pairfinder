# PairFinder Linux shell

The GTK shell opens two independent folders using PairFinder's Rust listing core. It hands file opens to the desktop's default MIME handler and exports standard file drops to other applications.

## Run on Linux

Use stable Rust, Python 3, PyGObject and the GTK 4 introspection libraries. The Ubuntu package names are `python3-gi` and `gir1.2-gtk-4.0`. Run the shell inside a desktop session from the repository root.

```sh
cargo build --no-default-features --bin pairfinder-list --bin pairfinder-recovery
/usr/bin/python3 prototypes/linux-shell/pairfinder.py
```

Both panes start in your home directory. Pass `--left` and `--right` with absolute folder paths to choose different starting folders. Pass `--core-dir` if you built the tools outside `target/debug`.

- Enter an absolute local path or choose a mounted volume in either pane. Up and Down select rows. Enter and double-click enter a folder or open a file in the registered MIME handler. Ctrl+L focuses the pane's path, Alt+Up goes to the parent and F5 refreshes.
- **Reveal** or Ctrl+E asks [FileManager1](https://wiki.freedesktop.org/Specifications/file-manager-interface/) to select the item. If the D-Bus handoff fails, PairFinder opens the parent folder in its default handler. The system file manager supplies any additional actions.
- Drag a regular file row to another app that accepts file drops. GTK offers a copy, and the receiving app decides how to use it.
- **Volumes** shows local mounts announced by GIO. You can enter a mount path directly when the desktop doesn't list it. If GIO reports that the volume you're browsing was removed, the affected pane returns home.

## Open folders from the desktop

After building the Rust helpers, install `desktop-file-utils` and register
PairFinder for your user account. The installer refreshes the desktop MIME
cache so GIO can discover PairFinder as a folder handler. The desktop entry
points to this checkout and the built helpers. Keep both in place or remove the
entry and register it again after moving either location.

```sh
/usr/bin/python3 prototypes/linux-shell/install-desktop.py --core-dir target/debug
```

Choose **PairFinder** in the application launcher or in **Open With** on
desktops that offer that menu for folders. One selected local folder opens in
the left pane. Two folders open in the order supplied by the desktop.
PairFinder also accepts absolute folder paths or
local `file:` URLs after `--` on its command line. [Desktop Entry Specification](https://specifications.freedesktop.org/desktop-entry/latest/exec-variables.html)

Registration does not edit your MIME defaults. On desktops that support
`xdg-mime`, you can explicitly choose PairFinder as the default for folders.
Switch only when the query shows a handler you can restore. Record its desktop
entry ID before setting PairFinder as the default.

```sh
xdg-mime query default inode/directory
xdg-mime default ai.omnimcp.PairFinder.desktop inode/directory
```

Query the default again to verify the switch. To restore the previous handler,
run `xdg-mime default` with the recorded ID and `inode/directory`, then query again.
To unregister PairFinder, remove the desktop entry printed by
the installer and run `update-desktop-database "${XDG_DATA_HOME:-$HOME/.local/share}/applications"`.
[Default application rules](https://specifications.freedesktop.org/mime-apps/latest/default.html)

## Safe Delete and Recovery

Create a dedicated owner-only directory on the same volume as the files. For example, when both are on your home volume, run the following commands once to set up the directory and launch the shell.

```sh
mkdir -m 700 "$HOME/.pairfinder-recovery"
/usr/bin/python3 prototypes/linux-shell/pairfinder.py --recovery-root "$HOME/.pairfinder-recovery"
```

Choose a different existing private directory with **Choose Recovery Folder** for another volume. Select a regular file or folder and choose **Safe Delete** or press Delete in the file list. Confirm the move into private Recovery. After restart, pass the same `--recovery-root` or choose the same folder. Open **Recovery**, select the record and choose **Restore** to return it to its original location.

The shared core refuses cross-volume moves and occupied restore paths. If the original path is occupied, use the [Recovery CLI](../../docs/recovery.md) to restore to another path. The selected Recovery folder is scoped to the current run and remains available via its path after restart.

## Conformance for [PF-805](https://github.com/OmniMCP-AI/pairfinder/issues/59)

Use a disposable fixture with separate left, right and drop folders, a nested directory, a text file and a private Recovery folder. Record the distribution, desktop, file manager and display backend.

| Check | Expected behavior |
| --- | --- |
| Browse both folders, use Ctrl+L, Alt+Up, Up and Down, then open a text file with Enter. | Each pane keeps its own location. The desktop's current default app opens the file. |
| Reveal a selected file. | The desktop file manager selects it. Without FileManager1, its containing folder opens through the folder association. |
| Browse a mounted volume and then detach it. | GIO-advertised local volumes appear in the menu. A pane on an announced removed volume returns home. |
| Drag a file to a second application's drop surface. | The receiving app gets the file and the source remains. |
| Safe Delete a file, close PairFinder, reopen with the same Recovery folder and restore it. | The file disappears from its original path, the record survives restart and restoring it preserves its contents. |
| Safe Delete a second file and create another file at its old location. | Restore reports the conflict and preserves both sets of contents. |

Close the test windows and remove the disposable files and volume. Run the repository's listing and Recovery tests to check the shared core.

### Installed folder handler in CI

The Ubuntu 24.04 CI job launches PairFinder from the registered GIO folder
association in an isolated D-Bus session under Xvfb. AT-SPI reads both pane
paths and the fixture filenames from the GTK window after one-folder and
two-folder launches. The check verifies that registration preserves the
session's existing folder default, that an explicit `xdg-mime` request selects
PairFinder, and that the recorded handler can be restored.
The Xfce results below cover file-manager interaction, drag-out and volume handling.

To repeat the CI check on Ubuntu, install `at-spi2-core`, `dbus-daemon`,
`desktop-file-utils`, `gir1.2-atspi-2.0`, `gir1.2-gtk-4.0`,
`libglib2.0-bin`, `python3-gi`, `xauth`, `xdg-utils` and `xvfb`. Build the Rust
helpers as shown above and run the desktop check.

```sh
sh prototypes/linux-shell/check-desktop.sh target/debug
```

### Observed results

Ubuntu 24.04.5 LTS on ARM64 ran Xfce 4.18.3 with Xfwm4 on an X11 virtual display, GTK 4.14.5, Thunar 4.18.8 and Mousepad 0.6.1. The checks used native keyboard and pointer events.

- Each pane kept its path while the other pane changed. Down and Enter entered the test subfolder. Enter opened its text file in Mousepad, the desktop's default for `text/plain`. Ctrl+L, Alt+Up and F5 worked.
- Ctrl+E selected the file in Thunar via FileManager1. In an isolated session bus without FileManager1 activation, Ctrl+E opened the containing folder through the default folder association.
- A separate 64 MiB ext4 block device appeared in **Volumes**. Its fixture file listed in the chosen pane. Unmounting returned that pane home and left the other pane in place.
- Dragging a text file into a Thunar folder produced a byte-for-byte copy and retained the source.
- Safe Delete removed the original file. Recovery reopened the record after the PairFinder process exited and restarted. Restore returned the original bytes. Restoring over an occupied name preserved the replacement and the Recovery copy.
- The shared listing and Recovery suites passed with `--no-default-features` on Ubuntu and macOS using `--test listing --test listing_cli --test recovery --test recovery_cli`.

This prototype supports local paths and regular-file drag out. GNOME and KDE sessions, Wayland, drag in, cross-pane drops, and network volumes are outside the tested scope. The shared JSON listing omits names with invalid UTF-8. The shell loads each folder as a whole and targets small local directories.
