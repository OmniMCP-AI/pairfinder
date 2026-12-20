"""PairFinder's GTK shell for local Linux desktop conformance."""

import argparse
import json
import os
from pathlib import Path
import re
import subprocess
from urllib.parse import unquote_to_bytes, urlsplit

import gi

gi.require_version("Gdk", "4.0")
gi.require_version("Gtk", "4.0")
from gi.repository import Gdk, Gio, GLib, Gtk, Pango


def run_core(executable, *arguments):
    result = subprocess.run([executable, *arguments], capture_output=True)
    if result.returncode:
        raise OSError(result.stderr.decode(errors="replace").strip())
    return json.loads(result.stdout)


def button(label, callback):
    widget = Gtk.Button(label=label)
    widget.connect("clicked", lambda _: callback())
    return widget


def label(text):
    widget = Gtk.Label(label=text, xalign=0)
    widget.set_ellipsize(Pango.EllipsizeMode.END)
    return widget


def local_path(path):
    path = os.path.expanduser(path)
    if not os.path.isabs(path):
        raise ValueError("Enter an absolute local folder path.")
    return os.path.normpath(path)


def desktop_folder(value):
    try:
        if value.startswith("file:"):
            if any(ord(char) < 32 or ord(char) == 127 for char in value) or "?" in value or "#" in value:
                raise ValueError("Choose a valid local file URL.")
            uri = urlsplit(value)
            if uri.netloc not in ("", "localhost") or re.search(r"%(?![0-9a-fA-F]{2})", uri.path):
                raise ValueError("Choose a local folder.")
            value = unquote_to_bytes(uri.path).decode("utf-8")
        value.encode("utf-8")
        if "\0" in value or not os.path.isabs(value) or value.startswith("//"):
            raise ValueError("Choose a local absolute folder path.")
        path = local_path(value)
        if not os.path.isdir(path):
            raise ValueError("The selected folder is unavailable.")
        return path
    except (OSError, ValueError) as error:
        raise argparse.ArgumentTypeError(str(error)) from error


class Pane(Gtk.Box):
    def __init__(self, window, initial_path):
        super().__init__(orientation=Gtk.Orientation.VERTICAL, spacing=6)
        self.window = window
        self.path = None

        navigation = Gtk.Box(spacing=6)
        navigation.append(button("Up", self.go_up))
        self.address = Gtk.Entry(hexpand=True, placeholder_text="Absolute folder path")
        self.address.connect("activate", lambda entry: self.browse(entry.get_text()))
        navigation.append(self.address)
        self.mounts = Gtk.MenuButton(label="Volumes")
        navigation.append(self.mounts)
        self.append(navigation)

        self.rows = Gtk.ListBox(activate_on_single_click=False)
        self.rows.connect("row-activated", self.open_row)
        scroll = Gtk.ScrolledWindow(hscrollbar_policy=Gtk.PolicyType.NEVER, vexpand=True)
        scroll.set_child(self.rows)
        scroll.add_css_class("frame")
        self.append(scroll)

        actions = Gtk.Box(spacing=6)
        actions.append(button("Reveal", self.reveal))
        actions.append(button("Safe Delete…", self.safe_delete))
        actions.append(button("Refresh", self.refresh))
        self.append(actions)

        keys = Gtk.EventControllerKey()
        keys.set_propagation_phase(Gtk.PropagationPhase.CAPTURE)
        keys.connect("key-pressed", self.on_key)
        self.add_controller(keys)
        self.update_mounts()
        self.browse(initial_path, focus_rows=False)

    def on_key(self, _controller, key, _code, modifiers):
        modifiers &= Gtk.accelerator_get_default_mod_mask()
        if key == Gdk.KEY_l and modifiers == Gdk.ModifierType.CONTROL_MASK:
            self.address.grab_focus()
            self.address.select_region(0, -1)
        elif key == Gdk.KEY_F5 and not modifiers:
            self.refresh()
        elif key == Gdk.KEY_Up and modifiers == Gdk.ModifierType.ALT_MASK:
            self.go_up()
        elif key == Gdk.KEY_e and modifiers == Gdk.ModifierType.CONTROL_MASK:
            self.reveal()
        elif key == Gdk.KEY_Delete and not modifiers:
            focus = self.window.get_focus()
            if focus != self.rows and (not focus or not focus.is_ancestor(self.rows)):
                return False
            self.safe_delete()
        else:
            return False
        return True

    def browse(self, requested, focus_rows=True):
        try:
            path = local_path(requested)
            entries = run_core(self.window.listing, "--json", path)
        except (OSError, ValueError) as error:
            self.window.report(str(error))
            return False

        while row := self.rows.get_first_child():
            self.rows.remove(row)
        self.path = path
        self.address.set_text(path)
        for entry in entries:
            row = Gtk.ListBoxRow()
            row.path = os.path.join(path, entry["name"])
            row.kind = entry["kind"]
            name = entry["name"] + ("/" if row.kind == "directory" else "")
            name_label = label(name)
            name_label.set_margin_top(4)
            name_label.set_margin_bottom(4)
            name_label.set_margin_start(6)
            row.set_child(name_label)
            self.rows.append(row)
            if row.kind == "file":
                drag = Gtk.DragSource(actions=Gdk.DragAction.COPY)
                drag.connect("prepare", self.prepare_drag, row)
                row.add_controller(drag)
        self.window.report(f"{len(entries)} items")
        if focus_rows:
            self.focus_list()
        return True

    def focus_list(self):
        row = self.rows.get_row_at_index(0)
        if row:
            self.rows.select_row(row)
            row.grab_focus()
        else:
            self.rows.grab_focus()

    def refresh(self):
        self.browse(self.path or self.address.get_text())

    def go_up(self):
        if self.path:
            self.browse(os.path.dirname(self.path))

    def update_mounts(self):
        content = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=4)
        for mount in self.window.volume_monitor.get_mounts():
            root = mount.get_root().get_path()
            if root:
                content.append(button(mount.get_name(), lambda root=root: self.open_mount(root)))
        if content.get_first_child() is None:
            content.append(label("No local mounts listed"))
        popover = Gtk.Popover()
        popover.set_child(content)
        self.mounts.set_popover(popover)

    def open_mount(self, root):
        self.mounts.get_popover().popdown()
        self.browse(root)

    def mount_removed(self, root):
        if self.path and os.path.commonpath([root, self.path]) == root:
            if not self.browse(str(Path.home()), focus_rows=False):
                while row := self.rows.get_first_child():
                    self.rows.remove(row)
                self.path = None
                self.address.set_text("")
            self.window.report(f"Volume removed: {root}")

    def open_row(self, _rows, row):
        if row.kind == "directory" or (row.kind == "symlink" and os.path.isdir(row.path)):
            self.browse(row.path)
        elif row.kind in ("file", "symlink"):
            self.window.open_default(Gio.File.new_for_path(row.path))
        else:
            self.window.report("This entry cannot be opened.")

    def prepare_drag(self, _drag, _x, _y, row):
        uri = Gio.File.new_for_path(row.path).get_uri()
        data = GLib.Bytes.new(f"{uri}\r\n".encode("ascii"))
        return Gdk.ContentProvider.new_for_bytes("text/uri-list", data)

    def reveal(self):
        if row := self.rows.get_selected_row():
            self.window.reveal(Gio.File.new_for_path(row.path))
        else:
            self.window.report("Select an item to reveal.")

    def safe_delete(self):
        row = self.rows.get_selected_row()
        if not row or row.kind not in ("file", "directory"):
            self.window.report("Select a regular file or folder to move into Recovery.")
            return
        if not self.window.recovery_root:
            self.window.report("Choose a private Recovery folder on this volume first.")
            return

        source = row.path
        recovery_root = self.window.recovery_root
        dialog = Gtk.MessageDialog(
            transient_for=self.window, modal=True,
            text="Move to PairFinder Recovery?", secondary_text=source,
        )
        dialog.add_button("Cancel", Gtk.ResponseType.CANCEL)
        dialog.add_button("Move to Recovery", Gtk.ResponseType.ACCEPT)
        dialog.set_default_response(Gtk.ResponseType.CANCEL)

        def confirm(dialog, response):
            dialog.close()
            if response == Gtk.ResponseType.ACCEPT:
                try:
                    self.window.recovery("move", source, root=recovery_root)
                except (OSError, ValueError) as error:
                    self.window.report(str(error))
                    return
                self.window.refresh_panes()
                self.window.report("Moved to Recovery.")

        dialog.connect("response", confirm)
        dialog.present()


class Window(Gtk.ApplicationWindow):
    def __init__(self, app, options):
        super().__init__(application=app, title="PairFinder", default_width=960, default_height=540)
        self.listing = options.core_dir / "pairfinder-list"
        self.recovery_tool = options.core_dir / "pairfinder-recovery"
        self.recovery_root = options.recovery_root
        self.volume_monitor = Gio.VolumeMonitor.get()

        layout = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
        for side in ("top", "bottom", "start", "end"):
            getattr(layout, f"set_margin_{side}")(10)
        recovery_bar = Gtk.Box(spacing=6)
        recovery_bar.append(button("Recovery", self.show_recovery))
        recovery_bar.append(button("Choose Recovery Folder…", self.choose_recovery))
        self.root_label = label("")
        self.display_recovery_root()
        recovery_bar.append(self.root_label)
        layout.append(recovery_bar)
        self.status = label("")
        self.left = Pane(self, options.left)
        self.right = Pane(self, options.right)
        split = Gtk.Paned(
            orientation=Gtk.Orientation.HORIZONTAL, wide_handle=True, vexpand=True, position=459,
        )
        split.set_start_child(self.left)
        split.set_end_child(self.right)
        layout.append(split)
        layout.append(self.status)
        self.set_child(layout)
        self.set_focus(self.left.address)
        for signal in ("mount-added", "mount-changed", "mount-removed"):
            self.volume_monitor.connect(signal, self.mount_changed, signal)

    def report(self, message):
        self.status.set_text(message)
        self.status.set_tooltip_text(message)

    def refresh_panes(self):
        for pane in (self.left, self.right):
            if pane.path:
                pane.browse(pane.path, focus_rows=False)

    def mount_changed(self, _monitor, mount, signal):
        root = mount.get_root().get_path()
        for pane in (self.left, self.right):
            pane.update_mounts()
            if root and signal == "mount-removed":
                pane.mount_removed(root)

    def open_default(self, item, fallback=False):
        def completed(_source, result):
            try:
                Gio.AppInfo.launch_default_for_uri_finish(result)
                self.report("Opened the containing folder." if fallback else "Opened with the default app.")
            except GLib.Error as error:
                self.report(error.message)

        Gio.AppInfo.launch_default_for_uri_async(
            item.get_uri(), self.get_display().get_app_launch_context(), None, completed
        )

    def reveal(self, item):
        def completed(connection, result):
            try:
                connection.call_finish(result)
                self.report("Sent the selected item to the file manager.")
            except GLib.Error:
                self.open_default(item.get_parent(), fallback=True)

        try:
            connection = Gio.bus_get_sync(Gio.BusType.SESSION, None)
            connection.call(
                "org.freedesktop.FileManager1", "/org/freedesktop/FileManager1",
                "org.freedesktop.FileManager1", "ShowItems",
                GLib.Variant("(ass)", ([item.get_uri()], "")), None,
                Gio.DBusCallFlags.NONE, 3000, None, completed,
            )
        except GLib.Error:
            self.open_default(item.get_parent(), fallback=True)

    def display_recovery_root(self):
        message = self.recovery_root or "Choose an existing private folder on the same volume"
        self.root_label.set_text(message)
        self.root_label.set_tooltip_text(message)

    def choose_recovery(self):
        chooser = Gtk.FileChooserNative.new(
            "Choose a private Recovery folder", self, Gtk.FileChooserAction.SELECT_FOLDER,
            "Use Folder", "Cancel",
        )

        def selected(chooser, response):
            if response == Gtk.ResponseType.ACCEPT:
                path = chooser.get_file().get_path()
                try:
                    if not path:
                        raise ValueError("Choose a local folder.")
                    self.recovery("list", root=path)
                except (OSError, ValueError) as error:
                    self.report(str(error))
                else:
                    self.recovery_root = path
                    self.display_recovery_root()
                    self.report("Recovery folder selected.")
            chooser.destroy()

        chooser.connect("response", selected)
        chooser.show()

    def recovery(self, action, *arguments, root=None):
        root = root or self.recovery_root
        if not root:
            raise ValueError("Choose a private Recovery folder first.")
        return run_core(
            self.recovery_tool, "--protect", self.listing, "--protect", self.recovery_tool,
            "--protect", Path(__file__).resolve(), root, action, *arguments,
        )

    def show_recovery(self):
        try:
            records = self.recovery("list")
        except (OSError, ValueError) as error:
            self.report(str(error))
            return

        dialog = Gtk.Dialog(title="PairFinder Recovery", transient_for=self, modal=True)
        dialog.set_default_size(640, 360)
        dialog.add_button("Close", Gtk.ResponseType.CLOSE)
        restore = dialog.add_button("Restore", Gtk.ResponseType.ACCEPT)
        restore.set_sensitive(False)
        rows = Gtk.ListBox()
        rows.set_placeholder(label("Recovery is empty."))
        details = label("")
        details.set_wrap(True)
        scroll = Gtk.ScrolledWindow(vexpand=True)
        scroll.set_child(rows)
        content = dialog.get_content_area()
        content.append(scroll)
        content.append(details)

        for record in records:
            row = Gtk.ListBoxRow()
            row.record = record
            message = record.get("original_path") or f"{record['id']}: {record['error']}"
            title = label(message)
            title.set_tooltip_text(message)
            row.set_child(title)
            rows.append(row)

        def selection_changed(_rows, row):
            restore.set_sensitive(row is not None and row.record["status"] == "ready")

        def respond(_dialog, response):
            if response != Gtk.ResponseType.ACCEPT:
                dialog.close()
                return
            record = rows.get_selected_row().record
            path = record["original_path"]
            if "original_path_bytes" in record:
                path = bytes(record["original_path_bytes"])
            try:
                self.recovery("restore", record["id"], path)
            except (OSError, ValueError) as error:
                details.set_text(str(error))
                return
            dialog.close()
            self.refresh_panes()
            self.report("Restored to the original location.")

        rows.connect("row-selected", selection_changed)
        dialog.connect("response", respond)
        dialog.present()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--core-dir", type=Path, default=Path("target/debug"),
                        help="directory containing pairfinder-list and pairfinder-recovery")
    parser.add_argument("--left", type=local_path, default=str(Path.home()))
    parser.add_argument("--right", type=local_path, default=str(Path.home()))
    parser.add_argument("--recovery-root", type=local_path,
                        help="existing private same-volume Recovery folder")
    parser.add_argument("folders", nargs="*", type=desktop_folder,
                        help="one or two local folders or file URLs from the desktop")
    options = parser.parse_args()
    if len(options.folders) > 2:
        parser.error("Choose one or two folders.")
    if options.folders:
        options.left = options.folders[0]
    if len(options.folders) == 2:
        options.right = options.folders[1]
    options.core_dir = options.core_dir.resolve()
    for name in ("pairfinder-list", "pairfinder-recovery"):
        if not os.access(options.core_dir / name, os.X_OK):
            parser.error(f"{options.core_dir / name} is missing or not executable")

    app = Gtk.Application(flags=Gio.ApplicationFlags.NON_UNIQUE)
    app.connect("activate", lambda app: Window(app, options).present())
    return app.run([])


if __name__ == "__main__":
    raise SystemExit(main())
