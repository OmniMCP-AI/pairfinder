"""Exercise the registered folder handler and observe the real GTK window via AT-SPI."""

from contextlib import contextmanager, suppress
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import time

import gi

gi.require_version("Atspi", "2.0")
from gi.repository import Atspi, Gio, GLib


DESKTOP_ID = "ai.omnimcp.PairFinder.desktop"
FOLDER_TYPE = "inode/directory"


@contextmanager
def launch(app, folders):
    pids = []
    try:
        launched = app.launch_uris_as_manager(
            [folder.as_uri() for folder in folders], None,
            GLib.SpawnFlags.DO_NOT_REAP_CHILD, None, None,
            lambda _app, pid, *_: pids.append(pid), None,
        )
        assert launched and len(pids) == 1, f"Expected one GTK process, got {pids}"
        yield pids[0]
    finally:
        for pid in pids:
            with suppress(ProcessLookupError):
                os.kill(pid, signal.SIGKILL)
            os.waitpid(pid, 0)


def descendants(node):
    for index in range(node.get_child_count()):
        child = node.get_child_at_index(index)
        if child is not None:
            yield child
            yield from descendants(child)


def check_window(pid, folders, rows):
    desktop = Atspi.get_desktop(0)
    deadline = time.monotonic() + 10
    observed = None
    while time.monotonic() < deadline:
        for index in range(desktop.get_child_count()):
            application = desktop.get_child_at_index(index)
            if application is None or application.get_process_id() != pid:
                continue
            nodes = list(descendants(application))
            paths = []
            labels = set()
            for node in nodes:
                if node.get_role() == Atspi.Role.TEXT:
                    paths.append(Atspi.Text.get_text(node, 0, Atspi.Text.get_character_count(node)))
                elif node.get_role() == Atspi.Role.LABEL:
                    labels.add(node.get_name())
            observed = (paths, sorted(labels))
            if paths == [str(folder) for folder in folders] and rows <= labels:
                return
        time.sleep(0.1)
    raise AssertionError(f"Expected panes {folders} with rows {rows}, observed {observed}")


def folder_default():
    return subprocess.check_output(
        ["xdg-mime", "query", "default", FOLDER_TYPE], text=True,
    ).strip()


def check_default_override(previous_default):
    try:
        subprocess.run(["xdg-mime", "default", DESKTOP_ID, FOLDER_TYPE], check=True)
        assert folder_default() == DESKTOP_ID, "Opting in did not set PairFinder as the folder default"
    finally:
        subprocess.run(["xdg-mime", "default", previous_default, FOLDER_TYPE], check=True)
    assert folder_default() == previous_default, "The previous folder default was not restored"
    print("The explicit default change selected PairFinder and restored the previous folder handler.")


def main(core_dir, fixture):
    checkout = fixture / "launch % folder"
    checkout.mkdir()
    for name in ("install-desktop.py", "pairfinder.py"):
        shutil.copy(Path(__file__).with_name(name), checkout)
    helpers = fixture / "helpers with spaces"
    helpers.mkdir()
    for name in ("pairfinder-list", "pairfinder-recovery"):
        (helpers / name).symlink_to(core_dir / name)

    applications = Path(os.environ["XDG_DATA_HOME"]) / "applications"
    applications.mkdir(parents=True)
    baseline = "pairfinder-test-default.desktop"
    (applications / baseline).write_text(
        "[Desktop Entry]\nType=Application\nName=Folder Association Fixture\n"
        "Exec=/usr/bin/true %U\nMimeType=inode/directory;\n", encoding="utf-8",
    )
    subprocess.run(["gio", "mime", FOLDER_TYPE, baseline], check=True)
    previous_default = folder_default()
    assert previous_default == baseline, "xdg-mime did not report the fixture folder default"
    subprocess.run([sys.executable, checkout / "install-desktop.py",
                    "--core-dir", helpers], check=True)

    default_app = Gio.AppInfo.get_default_for_type(FOLDER_TYPE, False)
    assert default_app and default_app.get_id() == baseline, "Registration changed the folder default"
    assert folder_default() == previous_default, "Registration changed the xdg-mime folder default"
    app = next((app for app in Gio.AppInfo.get_recommended_for_type(FOLDER_TYPE)
                if app.get_id() == DESKTOP_ID), None)
    assert app is not None, "GIO does not offer PairFinder as a folder handler"

    left = fixture / "left # 100%"
    right = fixture / "right café"
    left.mkdir()
    right.mkdir()
    (left / "left proof.txt").touch()
    (right / "right proof.txt").touch()

    Atspi.init()
    with launch(app, [left]) as pid:
        check_window(pid, [left, Path.home()], {"left proof.txt"})
    with launch(app, [right, left]) as pid:
        check_window(pid, [right, left], {"right proof.txt", "left proof.txt"})
    print("Installed folder handler opened one and two folders in the expected GTK panes.")
    check_default_override(previous_default)


def interrupted(signum, _frame):
    raise SystemExit(128 + signum)


if __name__ == "__main__":
    signal.signal(signal.SIGINT, interrupted)
    signal.signal(signal.SIGTERM, interrupted)
    main(*map(Path, sys.argv[1:]))
