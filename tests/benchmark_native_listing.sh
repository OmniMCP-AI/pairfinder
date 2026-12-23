#!/bin/bash
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd -P)"
scratch="$(mktemp -d /private/tmp/pairfinder-native-listing.XXXXXX)"
app="$scratch/PairFinder.app"
fixture_id="ai.omnimcp.pfbench.${scratch##*.}"
fixture_plist="$HOME/Library/Preferences/$fixture_id.plist"
probe_pid=
lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

owned_pids() {
    ps -axo pid=,comm= | awk -v prefix="$app/Contents/" 'index($2, prefix) == 1 {print $1}'
}

fixture_preferences_present() {
    /usr/bin/defaults "$@" read "$fixture_id" >/dev/null 2>&1
}

clear_fixture_preferences() {
    if fixture_preferences_present "$@"; then
        /usr/bin/defaults "$@" delete "$fixture_id" 2>/dev/null || true
    fi
    # A successful defaults delete can leave an empty normal plist behind.
    if [[ $# -eq 0 ]]; then
        if [[ -f $fixture_plist && ! -L $fixture_plist ]]; then
            python3 - "$fixture_plist" <<'PY' || return
import plistlib
from pathlib import Path
from sys import argv

plist = Path(argv[1])
if plistlib.loads(plist.read_bytes()) != {}:
    raise SystemExit(1)
plist.unlink()
PY
        fi
        [[ ! -e $fixture_plist && ! -L $fixture_plist ]] || return 1
    fi
    ! fixture_preferences_present "$@"
}

cleanup() {
    local pid cleanup_failed=0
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
            cleanup_failed=1
        fi
        if ! clear_fixture_preferences; then
            printf 'Could not remove preferences domain %s\n' "$fixture_id" >&2
            cleanup_failed=1
        fi
        if ! clear_fixture_preferences -currentHost; then
            printf 'Could not remove current-host preferences domain %s\n' "$fixture_id" >&2
            cleanup_failed=1
        fi
    fi
    find "$scratch" -depth -delete
    return "$cleanup_failed"
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
if [[ -e $fixture_plist || -L $fixture_plist ]] ||
    fixture_preferences_present || fixture_preferences_present -currentHost; then
    printf 'Fixture preferences domain %s is already in use\n' "$fixture_id" >&2
    exit 1
fi
bash "$repo/prototypes/mac-shell/build-app.sh" --release "$scratch" >&2
mkdir "$scratch/fixture" "$scratch/homes"
python3 - "$app/Contents/Info.plist" "$fixture_id" "$scratch/fixture" <<'PY'
import plistlib
from pathlib import Path
from sys import argv

plist = Path(argv[1])
bundle = plistlib.loads(plist.read_bytes())
bundle["CFBundleIdentifier"] = argv[2]
bundle.pop("NSServices", None)
bundle.pop("CFBundleURLTypes", None)
plist.write_bytes(plistlib.dumps(bundle))

folder = Path(argv[3])
for index in range(100_000):
    (folder / f"entry-{index:05d}.txt").touch(exist_ok=False)
PY
swiftc -O -parse-as-library "$repo/prototypes/mac-shell/Checks/ListingPerformance/main.swift" \
    "$repo/prototypes/mac-shell/Sources/MacShellSpike/NativeStartupTrace.swift" -o "$scratch/listing-probe"
startup_trace=
if [[ ${PAIRFINDER_TRACE_NATIVE_STARTUP:-0} == 1 ]]; then
    startup_trace="$scratch/startup-trace"
    touch "$startup_trace"
fi
PAIRFINDER_NATIVE_STARTUP_TRACE="$startup_trace" \
    "$scratch/listing-probe" "$app" "$scratch/fixture" "$scratch/homes" "${1:-7}" &
probe_pid=$!
status=0
wait "$probe_pid" || status=$?
probe_pid=
if [[ -n $startup_trace ]]; then
    LC_ALL=C sort -n "$startup_trace" >&2
fi
exit "$status"
