"""Register the PairFinder GTK shell for the current Linux desktop user."""

import argparse
import os
from pathlib import Path
import shutil
import subprocess
import sys
from tempfile import NamedTemporaryFile


DESKTOP_ID = "ai.omnimcp.PairFinder.desktop"


def exec_argument(path):
    text = str(path)
    if any(ord(char) < 32 or ord(char) == 127 for char in text):
        raise ValueError("Desktop entry paths must not contain control characters.")
    # Exec quoting is decoded after desktop entry string escaping.
    quoted = "".join("\\" + char if char in '\\"`$' else char for char in text)
    return '"' + quoted.replace("\\", "\\\\").replace("%", "%%") + '"'


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--core-dir", type=Path, default=Path("target/debug"),
                        help="directory containing pairfinder-list and pairfinder-recovery")
    args = parser.parse_args()
    helpers = args.core_dir.resolve()
    for name in ("pairfinder-list", "pairfinder-recovery"):
        tool = helpers / name
        if not tool.is_file() or not os.access(tool, os.X_OK):
            parser.error(f"{tool} is missing or not executable")

    launcher = Path(__file__).resolve().with_name("pairfinder.py")
    data = os.environ.get("XDG_DATA_HOME") or Path.home() / ".local" / "share"
    applications = Path(data) / "applications"
    if not applications.is_absolute():
        parser.error("XDG_DATA_HOME must be an absolute path")
    update_database = shutil.which("update-desktop-database")
    if not update_database:
        parser.error("Install desktop-file-utils to register the folder handler.")
    entry = applications / DESKTOP_ID
    try:
        command = " ".join([exec_argument(sys.executable), exec_argument(launcher),
                            "--core-dir", exec_argument(helpers), "--", "%U"])
        applications.mkdir(parents=True, exist_ok=True)
        with NamedTemporaryFile(mode="w", encoding="utf-8", dir=applications,
                                prefix=".pairfinder-desktop-") as desktop:
            desktop.write(
                "[Desktop Entry]\nType=Application\nName=PairFinder\n"
                "Comment=Browse folders side by side\nCategories=Utility;FileManager;\n"
                "MimeType=inode/directory;\nTerminal=false\n"
                f"Exec={command}\n"
            )
            desktop.flush()
            os.link(desktop.name, entry)
        try:
            subprocess.run([update_database, str(applications)], check=True)
        except (OSError, subprocess.CalledProcessError):
            entry.unlink()
            raise
    except FileExistsError:
        parser.error(f"A desktop entry already exists at {entry}. Remove it before reinstalling.")
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        parser.error(str(error))
    print(entry)


if __name__ == "__main__":
    main()
