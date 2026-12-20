import os
import subprocess
import sys
import tempfile
import time

binary = os.path.abspath(sys.argv[1])
count = int(sys.argv[2]) if len(sys.argv) > 2 else 100_000
with tempfile.TemporaryDirectory(prefix="pairfinder-list-bench-") as directory:
    for i in range(count):
        open(os.path.join(directory, f"item-{i:06d}"), "wb").close()
    for trial in range(3):
        start = time.monotonic()
        process = subprocess.Popen([binary, directory], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            first = None
            records = 0
            while chunk := os.read(process.stdout.fileno(), 65536):
                if first is None:
                    first = time.monotonic() - start
                records += chunk.count(b"\0")
            error = process.stderr.read()
            status = process.wait(timeout=60)
            elapsed = time.monotonic() - start
            if status != 0 or records != count:
                raise RuntimeError(f"status={status}, rows={records}, stderr={error!r}")
            print(f"trial={trial + 1} rows={records} first={first:.3f}s complete={elapsed:.3f}s", flush=True)
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()
            process.stdout.close()
            process.stderr.close()
