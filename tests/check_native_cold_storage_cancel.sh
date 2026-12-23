#!/bin/bash
set -euo pipefail

[[ $# -eq 0 || ( $# -eq 1 && $1 == --fixture-only ) ]]
[[ $(uname -s) == Darwin ]]
repo=$(cd "$(dirname "$0")/.." && pwd -P)
source_dir="$repo/prototypes/mac-shell/Checks/ColdStorageCancel"
scratch=$(mktemp -d /private/tmp/pairfinder-cold-storage-cancel.XXXXXX)
app="$scratch/PairFinder.app"
bundle_id="ai.omnimcp.pfcoldcancel.${scratch##*.}"
preferences="$HOME/Library/Preferences"
saved_state="$HOME/Library/Saved Application State/$bundle_id.savedState"
registration=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
owned_group=
launch_attempted=0
shopt -s nullglob

owned_app_pids() {
    ps -axo pid=,comm= | awk -v app="$app/Contents/" -v alias="${app#/private}/Contents/" \
        'index($2, app) == 1 || index($2, alias) == 1 {print $1}'
}

reap_group() {
    [[ -n $owned_group ]] || return 0
    local pid
    local descendants=()
    # SwiftPM can use separate compiler groups. The build, module and cache
    # arguments include the unique scratch path even if a child is reparented.
    while read -r pid; do descendants+=("$pid"); done < <(
        ps -ww -axo pid=,ppid=,ucomm=,args= | awk -v root="$owned_group" -v scratch="$scratch/" -v shell_pid="$$" '
            {
                parent[$1] = $2
                tool = $3 ~ /^(cargo|rustc|rust-objcopy|swift|swift-[a-z-]+|clang|clang-[0-9]+|ld|ld64|dsymutil)$/
                if ($1 != root && $1 != shell_pid && tool && index($0, scratch)) owned[$1] = 1
            }
            END {
                for (pid in parent) {
                    for (ancestor = parent[pid]; ancestor > 1; ancestor = parent[ancestor]) {
                        if (ancestor == root) { owned[pid] = 1; break }
                    }
                }
                for (pid in owned) print pid
            }')
    if [[ ${#descendants[@]} -gt 0 ]]; then
        printf 'Stopping descendants of %s: %s\n' "$owned_group" "${descendants[*]}"
        kill -TERM "${descendants[@]}" 2>/dev/null || true
    fi
    if kill -0 -- "-$owned_group" 2>/dev/null; then
        kill -TERM -- "-$owned_group" 2>/dev/null || true
        sleep 0.2
        kill -KILL -- "-$owned_group" 2>/dev/null || true
    fi
    if [[ ${#descendants[@]} -gt 0 ]]; then kill -KILL "${descendants[@]}" 2>/dev/null || true; fi
    wait "$owned_group" 2>/dev/null || true
    for _ in {1..20}; do
        if ! kill -0 -- "-$owned_group" 2>/dev/null; then
            printf 'Verified owned process group %s stopped\n' "$owned_group"
            owned_group=
            for pid in "${descendants[@]+${descendants[@]}}"; do
                if ps -p "$pid" -o stat= | grep -qv '^[[:space:]]*Z'; then
                    printf 'Owned subprocess %s is still running\n' "$pid" >&2
                    return 1
                fi
            done
            return 0
        fi
        sleep 0.1
    done
    printf 'Owned process group %s is still running\n' "$owned_group" >&2
    return 1
}

run_owned() {
    local result=0
    set -m
    "$@" &
    owned_group=$!
    set +m
    printf 'Owned process group %s for %s\n' "$owned_group" "$1" >&2
    wait "$owned_group" || result=$?
    reap_group || return 1
    return "$result"
}

fixture_preferences_present() {
    [[ -e "$preferences/$bundle_id.plist" || -L "$preferences/$bundle_id.plist" ||
       -e "$saved_state" || -L "$saved_state" ]] || return 1
}

cleanup() {
    local status=$? pid path
    trap - EXIT
    trap '' INT TERM
    if [[ -d "$scratch/gate" ]]; then touch "$scratch/gate/release" || status=1; fi
    reap_group || status=1
    for pid in $(owned_app_pids); do
        printf 'Stopping owned app or helper PID %s\n' "$pid"
        kill -KILL "$pid" 2>/dev/null || true
    done
    for _ in {1..20}; do
        [[ -n $(owned_app_pids) ]] || break
        sleep 0.1
    done
    if [[ -n $(owned_app_pids) ]]; then
        printf 'Owned app or helper PIDs still running at %s: %s\n' "$app" "$(owned_app_pids)" >&2
        exit 1
    fi
    if [[ $launch_attempted == 1 ]]; then
        "$registration" -u "$app" >/dev/null 2>&1 || true
        "$scratch/probe" --check-registration "$bundle_id" || status=1
        defaults delete "$bundle_id" >/dev/null 2>&1 || true
        defaults -currentHost delete "$bundle_id" >/dev/null 2>&1 || true
        for path in "$preferences/$bundle_id.plist" "$preferences/ByHost/$bundle_id".*.plist "$saved_state"; do
            if [[ -L $path ]]; then
                rm -f -- "$path" || status=1
            elif [[ -e $path ]]; then
                find "$path" -depth -delete || status=1
            fi
            if [[ -e $path || -L $path ]]; then
                printf 'Fixture preference or window state remains at %s\n' "$path" >&2
                status=1
            fi
        done
        if defaults read "$bundle_id" >/dev/null 2>&1 || defaults -currentHost read "$bundle_id" >/dev/null 2>&1; then
            printf 'Fixture preferences domain %s remains registered\n' "$bundle_id" >&2
            status=1
        fi
    fi
    find "$scratch" -depth -delete || status=1
    if [[ -e $scratch || -L $scratch ]]; then
        printf 'Fixture files remain at %s\n' "$scratch" >&2
        status=1
    fi
    printf 'Checked owned processes and temporary paths for %s (status %s)\n' "$scratch" "$status"
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
printf 'Owned fixture %s, isolated bundle identifier %s\n' "$scratch" "$bundle_id"

host_preferences=("$preferences/ByHost/$bundle_id".*.plist)
if fixture_preferences_present || [[ ${#host_preferences[@]} -gt 0 ]] ||
   defaults read "$bundle_id" >/dev/null 2>&1 || defaults -currentHost read "$bundle_id" >/dev/null 2>&1; then
    printf 'Fixture preferences domain %s is already in use\n' "$bundle_id" >&2
    exit 1
fi

home="$scratch/home"
catalog="$home/Library/Application Support/PairFinder/ArchiveCatalog"
mkdir -p "$scratch/tmp" "$scratch/archive" "$scratch/gate" "$scratch/seed" "$home/transfer-fixture" "$catalog"
chmod 700 "$catalog"
export TMPDIR="$scratch/tmp"
export CARGO_HOME="$scratch/cargo-home"
export CLANG_MODULE_CACHE_PATH="$scratch/clang-modules"
export SWIFTPM_MODULECACHE_OVERRIDE="$scratch/swift-manifest-cache"

run_owned swiftc -parse-as-library -module-cache-path "$scratch/modules" "$source_dir/main.swift" -o "$scratch/probe"
HOME="$home" CFFIXED_USER_HOME="$home" "$scratch/probe" --check-home "$home"
"$scratch/probe" --check-registration "$bundle_id"
run_owned xcrun clang -Wall -Wextra -Werror -dynamiclib "$source_dir/pace-copy.c" -o "$scratch/pace-copy.dylib"
if ! run_owned bash "$repo/prototypes/mac-shell/build-app.sh" --release "$scratch" > "$scratch/build.log" 2>&1; then
    tail -n 100 "$scratch/build.log" >&2
    exit 1
fi
helper="$app/Contents/Helpers/pairfinder-archive"
test -x "$helper"

python3 -E - "$scratch" "$bundle_id" <<'PY'
from pathlib import Path
import plistlib
import sys

root, bundle_id = Path(sys.argv[1]), sys.argv[2]
plist = root / "PairFinder.app/Contents/Info.plist"
bundle = plistlib.loads(plist.read_bytes())
bundle["CFBundleIdentifier"] = bundle_id
for key in ("NSServices", "CFBundleURLTypes", "CFBundleDocumentTypes"):
    bundle.pop(key, None)
plist.write_bytes(plistlib.dumps(bundle))
source = root / "home/transfer-fixture"
(source / "first.bin").write_bytes(bytes(range(256)) * 8192)
(source / "second.bin").write_bytes(bytes(reversed(range(256))) * 4096)
(root / "seed/already-archived.txt").write_bytes(b"Existing verified archive and catalog entry\n")
PY

cat > "$scratch/archive-fixture" <<'SH'
#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")" && pwd -P)
source="$root/home"
archive="$root/archive"
catalog="$source/Library/Application Support/PairFinder/ArchiveCatalog"
helper="$root/PairFinder.app/Contents/Helpers/pairfinder-archive"
case "${1:-}" in
    preview) [[ $# -eq 5 && $2 -ef "$source" && $3 -ef "$archive" && $4 -ef "$catalog" && $5 == transfer-fixture ]] ;;
    --cancel-stdin)
        [[ $# -eq 7 && $2 == create && $3 -ef "$source" && $4 -ef "$archive" &&
           $5 -ef "$catalog" && $7 == transfer-fixture ]]
        export DYLD_INSERT_LIBRARIES="$root/pace-copy.dylib"
        export PF31_ARCHIVE_DESTINATION="$archive" PF31_GATE="$root/gate"
        ;;
    *) exit 2 ;;
esac
exec "$helper" "$@"
SH
chmod 700 "$scratch/archive-fixture"

cat > "$scratch/filesystem.py" <<'PY'
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import time

root, action = Path(sys.argv[1]), sys.argv[2]
helper = root / "PairFinder.app/Contents/Helpers/pairfinder-archive"
home = root / "home"
source = home / "transfer-fixture"
archive = root / "archive"
catalog = home / "Library/Application Support/PairFinder/ArchiveCatalog"
gate = root / "gate"


def preview(source, selection):
    return json.loads(subprocess.check_output([helper, "preview", source, archive, catalog, selection]))


def snapshot():
    entries = {}
    for directory in (source, archive, catalog):
        for item in sorted(directory.rglob("*")):
            assert not item.is_symlink(), item
            stat = item.stat()
            value = [stat.st_mode]
            if item.is_file():
                value += [stat.st_mtime_ns, hashlib.sha256(item.read_bytes()).hexdigest()]
            entries[str(item.relative_to(root))] = value
    return entries


baseline = root / "baseline.json"
if action == "seed":
    seed, name = root / "seed", "already-archived.txt"
    approved = preview(seed, name)["approval"]
    receipt = json.loads(subprocess.check_output([helper, "create", seed, archive, catalog, approved, name]))
    assert list(archive.iterdir()) == [Path(receipt["package"])]
    assert list(catalog.iterdir()) == [catalog / f'{receipt["id"]}.json']
    baseline.write_text(json.dumps(snapshot()))
elif action == "fixture-only":
    approved = preview(home, source.name)["approval"]
    with subprocess.Popen([root / "archive-fixture", "--cancel-stdin", "create", home, archive, catalog,
                           approved, source.name], stdin=subprocess.PIPE, stdout=subprocess.PIPE) as worker:
        try:
            for attempt in range(160):
                if (gate / "ready").exists() or worker.poll() is not None:
                    break
                time.sleep(.05)
            pid, staged = (gate / "ready").read_text().splitlines()
            staged = Path(staged)
            assert int(pid) == worker.pid
            assert staged.read_bytes() == (source / "first.bin").read_bytes()
            assert not (staged.parent / "second.bin").exists()
            worker.stdin.write(b"\x01")
            worker.stdin.flush()
            (gate / "release").touch()
            output, _ = worker.communicate(timeout=10)
            assert worker.returncode == 0 and json.loads(output)["status"] == "cancelled", output
            print(f"Pacing verified ready bytes and real worker cancellation for owned PID {pid}.")
        finally:
            (gate / "release").touch()
            if worker.poll() is None:
                worker.kill()
elif action == "check":
    assert snapshot() == json.loads(baseline.read_text()), "Source, archive or catalog differs from the baseline"
    print("Verified unchanged source files, existing archive and offline catalog with no staging or new records.")
else:
    raise ValueError(action)
PY

run_owned python3 -E "$scratch/filesystem.py" "$scratch" seed
if [[ ${1:-} == --fixture-only ]]; then
    run_owned python3 -E "$scratch/filesystem.py" "$scratch" fixture-only
else
    launch_attempted=1
    run_owned "$scratch/probe" "$app" "$scratch" "$bundle_id"
fi
run_owned python3 -E "$scratch/filesystem.py" "$scratch" check
