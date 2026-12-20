"""Measure PF-403 on 100,000 regular files with known exact and sample-only matches.

Usage: python3 tests/benchmark_duplicates.py /path/to/release/pairfinder-duplicates

PF-403 baseline: 7.204 s against a 30 s target on an Apple M4 with 24 GiB RAM
and an APFS SSD, macOS 27.2.1 (26B131), Release build with Rust 1.98.0.
The interval includes process startup and JSON output. It starts immediately
after fixture creation without flushing the filesystem cache.
"""

import argparse
import json
from pathlib import Path
import platform
import signal
import subprocess
import tempfile
import time


def interrupted(_signal, _frame):
    raise KeyboardInterrupt


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("scanner", type=Path)
    args = parser.parse_args()
    executable = args.scanner.resolve(strict=True)
    signal.signal(signal.SIGTERM, interrupted)

    file_bytes = 4096
    directories = 100
    files_per_directory = 1000
    with tempfile.TemporaryDirectory(prefix="pairfinder-duplicates-") as temporary:
        root = Path(temporary).resolve()
        zeroes = bytes(file_bytes - 4)
        for folder in range(directories):
            directory = root / f"folder-{folder:03}"
            directory.mkdir()
            first = (folder * files_per_directory).to_bytes(4, "little") + zeroes
            for index in range(files_per_directory):
                if index == 998:
                    # Same sampled bytes as file 0. The variation is inside the file.
                    content = first[:777] + b"x" + first[778:]
                elif index == 999:
                    content = first
                else:
                    identifier = folder * files_per_directory + index
                    content = identifier.to_bytes(4, "little") + zeroes
                (directory / f"file-{index:04}").write_bytes(content)

        start = time.monotonic()
        result = subprocess.run(
            [executable, root, "--preview"], capture_output=True, check=True, timeout=120
        )
        elapsed = time.monotonic() - start
        report = json.loads(result.stdout)
        assert report["complete"], report
        assert report["entriesScanned"] == 100_100, report["entriesScanned"]
        assert report["groupCount"] == 100, report["groupCount"]
        assert report["potentialBytes"] == 819_200, report["potentialBytes"]
        assert report["verifiedBytes"] == 409_600, report["verifiedBytes"]
        assert all(group["fileCount"] == 2 for group in report["groups"])
        print(f"{platform.platform()} · {directories * files_per_directory:,} files")
        print(f"Scan including process startup and report serialization: {elapsed:.3f} s")
        print(f"{report['groupCount']} verified groups, {report['verifiedBytes']:,} duplicate bytes")


if __name__ == "__main__":
    main()
