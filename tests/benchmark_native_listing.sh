#!/bin/bash
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd -P)"
scratch="$(mktemp -d /private/tmp/pairfinder-native-listing.XXXXXX)"
app="$scratch/PairFinder.app"
probe_pid=
lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

owned_pids() {
    ps -axo pid=,comm= | awk -v prefix="$app/Contents/" 'index($2, prefix) == 1 {print $1}'
}

cleanup() {
    local pid registration_failed=0
    if [[ -n $probe_pid ]]; then
        kill -TERM "$probe_pid" 2>/dev/null || true
        wait "$probe_pid" 2>/dev/null || true
    fi
    for pid in $(owned_pids); do
        kill -KILL "$pid" 2>/dev/null || true
    done
    for _ in {1..20}; do
        if [[ -z $(owned_pids) ]]; then break; fi
        sleep 0.1
    done
    if [[ -n $(owned_pids) ]]; then
        printf 'Processes for %s still running: %s\n' "$app" "$(owned_pids)" >&2
        return 1
    fi
    if [[ -d $app ]]; then
        if ! "$lsregister" -u "$app" >/dev/null; then
            printf 'Could not remove Launch Services registration for %s\n' "$app" >&2
            registration_failed=1
        fi
    fi
    find "$scratch" -depth -delete
    return "$registration_failed"
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
bash "$repo/prototypes/mac-shell/build-app.sh" --release "$scratch" >&2
mkdir "$scratch/fixture" "$scratch/homes"
python3 - "$scratch/fixture" <<'PY'
from pathlib import Path
from sys import argv

folder = Path(argv[1])
for index in range(100_000):
    (folder / f"entry-{index:05d}.txt").touch(exist_ok=False)
PY
swiftc -O -parse-as-library "$repo/prototypes/mac-shell/Checks/ListingPerformance/main.swift" -o "$scratch/listing-probe"
"$scratch/listing-probe" "$app" "$scratch/fixture" "$scratch/homes" "${1:-7}" &
probe_pid=$!
status=0
wait "$probe_pid" || status=$?
probe_pid=
exit "$status"
