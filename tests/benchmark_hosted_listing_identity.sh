#!/bin/bash
set -euo pipefail

if [[ ${GITHUB_ACTIONS:-} != true || ${RUNNER_ENVIRONMENT:-} != github-hosted ||
      ${RUNNER_OS:-} != macOS || ${RUNNER_ARCH:-} != ARM64 ||
      ${GITHUB_REPOSITORY:-} != OmniMCP-AI/pairfinder ||
      ${GITHUB_REF:-} != refs/heads/codex/pf10-native-listing-identity-diagnostic ||
      $(/usr/bin/uname -m) != arm64 ||
      $(/usr/sbin/sysctl -n hw.model) != VirtualMac* ||
      $(/usr/bin/sw_vers -productVersion) != 26.* ]]; then
    printf 'Hosted benchmark requires a GitHub-hosted arm64 macOS 26 virtual Mac.\n' >&2
    exit 1
fi

repo="$(cd "$(dirname "$0")/.." && pwd -P)"
base=b5060081f4a69990979c33b20c6591182e932a37
candidate="$(git -C "$repo" rev-parse HEAD^2)"
scratch="$(mktemp -d /private/tmp/pairfinder-hosted-quick-look.XXXXXX)"
probe="$scratch/listing-probe"
bundle_id=ai.omnimcp.pairfinder
stock="$scratch/A/PairFinder.app"
variant="$scratch/B/PairFinder.app"
support="$HOME/Library/Application Support/PairFinder"
lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
owned_group=

reap_group() {
    [[ -n $owned_group ]] || return 0
    if kill -0 -- "-$owned_group" 2>/dev/null; then
        kill -TERM -- "-$owned_group" 2>/dev/null || true
        for _ in {1..20}; do
            kill -0 -- "-$owned_group" 2>/dev/null || break
            sleep 0.1
        done
        kill -KILL -- "-$owned_group" 2>/dev/null || true
    fi
    wait "$owned_group" 2>/dev/null || true
    for _ in {1..20}; do
        if ! kill -0 -- "-$owned_group" 2>/dev/null; then
            printf 'Verified owned process group %s stopped\n' "$owned_group" >&2
            owned_group=
            return 0
        fi
        sleep 0.1
    done
    printf 'Owned process group %s still exists\n' "$owned_group" >&2
    return 1
}

run_owned() {
    local status=0
    # Job control gives long-running builds and the probe their own process group.
    # Launch Services apps are separate and are reaped by their exact scratch paths.
    set -m
    "$@" &
    owned_group=$!
    set +m
    printf 'Started owned process group %s (%s)\n' "$owned_group" "${1##*/}" >&2
    wait "$owned_group" || status=$?
    reap_group || return 1
    return "$status"
}

owned_pids() {
    ps -axo pid=,comm= | awk -v root="$scratch/" -v alias="${scratch#/private}/" \
        '$2 ~ /\/PairFinder[.]app\/Contents\// && (index($2, root) == 1 || index($2, alias) == 1) {print $1}'
}

reap_owned() {
    local pid pids
    for pid in $(owned_pids); do
        printf 'Reaping owned PID %s\n' "$pid"
        kill -KILL "$pid" 2>/dev/null || true
    done
    for _ in {1..20}; do
        pids="$(owned_pids)"
        [[ -n $pids ]] || return 0
        sleep 0.1
    done
    printf 'Owned processes remain under %s: %s\n' "$scratch" "$pids" >&2
    return 1
}

preferences_present() {
    local domain="$1" file
    /usr/bin/defaults read "$domain" >/dev/null 2>&1 && return 0
    /usr/bin/defaults -currentHost read "$domain" >/dev/null 2>&1 && return 0
    for file in "$HOME/Library/Preferences/$domain.plist" \
        "$HOME/Library/Preferences/ByHost/$domain".*.plist \
        "$HOME/Library/Saved Application State/$domain.savedState"; do
        [[ ! -e $file && ! -L $file ]] || return 0
    done
    return 1
}

clear_preferences() {
    local domain="$1"
    /usr/bin/defaults delete "$domain" >/dev/null 2>&1 || true
    /usr/bin/defaults -currentHost delete "$domain" >/dev/null 2>&1 || true
    # defaults can leave an empty plist. These exact paths were absent before the run.
    rm -f -- "$HOME/Library/Preferences/$domain.plist" \
        "$HOME/Library/Preferences/ByHost/$domain".*.plist &&
    rm -rf -- "$HOME/Library/Saved Application State/$domain.savedState" &&
    ! preferences_present "$domain" || {
        printf 'Could not remove runner preferences or saved state for %s\n' "$domain" >&2
        return 1
    }
}

clear_support() {
    if ! rm -rf -- "$support" || [[ -e $support || -L $support ]]; then
        printf 'Could not remove runner application support at %s\n' "$support" >&2
        return 1
    fi
}

cleanup() {
    local status=$? cleanup_failed=0 app
    trap - EXIT
    trap '' INT TERM
    reap_group || cleanup_failed=1
    reap_owned || cleanup_failed=1
    if [[ -f $scratch/launch-attempted ]]; then
        for app in "$stock" "$variant"; do
            # Launch Services may have registered only the first arm if it failed.
            "$lsregister" -u "$app" >/dev/null 2>&1 || true
            if ! "$probe" --verify-hosted-unregistered "$app" "$scratch/fixture" "$scratch/homes"; then
                printf 'Could not verify Launch Services unregistration for %s\n' "$app" >&2
                cleanup_failed=1
            fi
        done
        clear_preferences "$bundle_id" || cleanup_failed=1
        clear_support || cleanup_failed=1
        reap_owned || cleanup_failed=1
    fi
    if ! find "$scratch" -depth -delete || [[ -e $scratch || -L $scratch ]]; then
        printf 'Could not remove temporary launch root %s\n' "$scratch" >&2
        cleanup_failed=1
    fi
    if [[ $cleanup_failed -eq 0 ]]; then
        printf 'Verified process, registration, preference and temporary file cleanup for %s\n' "$scratch"
    else
        status=1
    fi
    exit "$status"
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
printf 'Created benchmark scratch directory %s\n' "$scratch"

export CARGO_HOME="$scratch/cargo-home"
export CLANG_MODULE_CACHE_PATH="$scratch/clang-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$scratch/swift-manifest-cache"
mkdir "$scratch/tmp"
export TMPDIR="$scratch/tmp"

if preferences_present "$bundle_id" || [[ -e $support || -L $support ]]; then
    printf 'PairFinder already has runner preferences, saved state, or app support.\n' >&2
    exit 1
fi
sw_vers
uname -m
sysctl hw.model hw.memsize hw.ncpu hw.physicalcpu hw.logicalcpu
sysctl -n machdep.cpu.brand_string 2>/dev/null || true
xcode_version="$(xcodebuild -version)"
swift_version="$(swift --version)"
printf '%s\n' "$xcode_version" "$swift_version"
if ! [[ $xcode_version =~ ^Xcode\ (26|27)\. && $swift_version =~ Apple\ Swift\ version\ 6\. ]]; then
    printf 'Expected a supported Xcode release with Apple Swift 6.\n' >&2
    exit 1
fi
rustc --version
df -P "$scratch"
volume=$(df -P "$scratch" | awk 'NR == 2 {print $1}')
[[ $(diskutil info -plist "$volume" | plutil -extract FilesystemType raw -o - -) == apfs ]]
diskutil info "$volume" | awk '/File System Personality|Type \(Bundle\)|Device Location|Protocol|Solid State|Virtual|Disk Size/ {print}'
run_owned swiftc -O -parse-as-library -module-cache-path "$scratch/module-cache" \
    "$repo/prototypes/mac-shell/Checks/QuickLookLatency/main.swift" -o "$probe"
"$probe" --hosted-preflight

mkdir "$scratch/A" "$scratch/B" "$scratch/base" "$scratch/candidate" "$scratch/fixture" "$scratch/homes"
test "$(git -C "$repo" rev-parse "$candidate^")" = "$base"
git -C "$repo" diff --name-only "$base" "$candidate" | diff -u - <(printf '%s\n' \
    prototypes/mac-shell/Package.swift \
    prototypes/mac-shell/Sources/MacShellSpike/MacShellSpike.swift \
    prototypes/mac-shell/Sources/QuickLookPreview/QuickLookPreview.m \
    prototypes/mac-shell/Sources/QuickLookPreview/include/QuickLookPreview.h)
git -C "$repo" archive "$base" | tar -xf - -C "$scratch/base"
git -C "$repo" archive "$candidate" prototypes/mac-shell | tar -xf - -C "$scratch/candidate"
package="$scratch/base/prototypes/mac-shell"
printf 'Building the default release from %s and %s with %s\n' "$base" "$candidate" "${swift_version%%$'\n'*}"
if ! run_owned bash "$package/build-app.sh" --release "$scratch/A" > "$scratch/build.log" 2>&1; then
    tail -n 80 "$scratch/build.log" >&2
    exit 1
fi
awk '/owned process group|warning: stripping debug info|Rust .*notices are missing or incomplete/' "$scratch/build.log" |
    LC_ALL=C sort -u

# Keep non-Swift resources identical by copying the assembled developer bundle.
ditto "$stock" "$variant"
candidate_package="$scratch/candidate/prototypes/mac-shell"
if ! run_owned swift build --package-path "$candidate_package" --scratch-path "$scratch/swift-candidate" --configuration release \
    --product MacShellSpike > "$scratch/swift-candidate.log" 2>&1; then
    tail -n 80 "$scratch/swift-candidate.log" >&2
    exit 1
fi
awk '/owned process group/' "$scratch/swift-candidate.log"
variant_products="$(swift build --package-path "$candidate_package" --scratch-path "$scratch/swift-candidate" --configuration release --show-bin-path)"
mkdir "$scratch/stock-signature"
stock_main="$scratch/stock-signature/MacShellSpike"
variant_main="$variant_products/MacShellSpike"
cp "$stock/Contents/MacOS/PairFinder" "$stock_main"
codesign --verify --strict "$stock_main"
codesign --verify --strict "$variant_main"
cp "$variant_main" "$variant/Contents/MacOS/PairFinder"
cmp "$package/Info.plist" "$stock/Contents/Info.plist"
test -x "$stock/Contents/Helpers/pairfinder-list"
test ! -e "$stock/Contents/MacOS/pairfinder-list"
printf 'Verified the listing helper is packaged at Contents/Helpers/pairfinder-list.\n'

python3 - "$scratch" "$stock_main" "$variant_main" <<'PY'
from pathlib import Path
import re
import secrets
import struct
import subprocess
from sys import argv

root = Path(argv[1])
stock, variant = (root / arm / "PairFinder.app" for arm in "AB")
main = Path("Contents/MacOS/PairFinder")


def inventory(app):
    return {path.relative_to(app) for path in app.rglob("*") if path.is_file()}


def text_section_size(data):
    magic, _, _, _, count, _, _, _ = struct.unpack_from("<IiiIIIII", data)
    if magic != 0xfeedfacf:
        raise SystemExit("Expected a thin 64-bit little-endian Mach-O")
    offset = 32
    for _ in range(count):
        command, size = struct.unpack_from("<II", data, offset)
        if command == 0x19:
            section_count = struct.unpack_from("<I", data, offset + 64)[0]
            for index in range(section_count):
                entry = offset + 72 + 80 * index
                name, segment, _, length = struct.unpack_from("<16s16sQQ", data, entry)
                if name.rstrip(b"\0") == b"__text" and segment.rstrip(b"\0") == b"__TEXT":
                    return length
        offset += size
    raise SystemExit("Expected a Swift executable with a __TEXT,__text section")


def identity(executable):
    result = subprocess.check_output(["codesign", "-d", "--verbose=4", executable],
                                     stderr=subprocess.STDOUT, text=True)
    return tuple(re.search(pattern, result, re.MULTILINE)[0] for pattern in (
        r"^Identifier=.*$", r"^Signature=.*$", r"\bflags=0x[0-9a-f]+\([^)]*\)", r"^TeamIdentifier=.*$",
    ))


resources = inventory(stock)
if resources != inventory(variant) or main not in resources:
    raise SystemExit("Paired bundle inventories differ")
for path in resources - {main}:
    if (stock / path).read_bytes() != (variant / path).read_bytes():
        raise SystemExit(f"Non-main bundle file differs: {path}")
print(f"Paired bundles have {len(resources) - 1} byte-identical non-main files")

executable_a, executable_b = stock / main, variant / main
bytes_a, bytes_b = executable_a.read_bytes(), executable_b.read_bytes()
if bytes_a == bytes_b:
    raise SystemExit("The browser builds are byte-identical")
if identity(argv[2]) != identity(argv[3]):
    raise SystemExit("Pair binaries differ in their linker signing identity or flags")
dependencies = [
    subprocess.check_output(["otool", "-L", executable], text=True).splitlines()[1:]
    for executable in (executable_a, executable_b)
]
if not any('QuickLookUI.framework' in line for line in dependencies[0]):
    raise SystemExit("The stock app did not have the expected direct Quick Look edge.")
if any('QuickLookUI.framework' in line or 'libswiftQuickLookUI' in line for line in dependencies[1]):
    raise SystemExit("The candidate app still imports Quick Look directly.")
print(f"Dynamic library import records identical: {dependencies[0] == dependencies[1]}")
if dependencies[0] != dependencies[1]:
    print("Stock-only records:", sorted(set(dependencies[0]) - set(dependencies[1])))
    print("Candidate-only records:", sorted(set(dependencies[1]) - set(dependencies[0])))
print(f"Full binary bytes: stock {len(bytes_a)}, candidate {len(bytes_b)}")
print(f"__text instruction bytes: stock {text_section_size(bytes_a)}, candidate {text_section_size(bytes_b)}")
print("Both standalone Swift linker signatures verified.")

for index in range(100_000):
    (root / "fixture" / f"entry-{index:05d}.txt").touch(exist_ok=False)
if sum(1 for _ in (root / "fixture").iterdir()) != 100_000:
    raise SystemExit("Expected exactly 100,000 cache-warm fixture files")
(root / "initial-order").write_text(secrets.choice(("AB", "BA")))
PY

initial_order="$(cat "$scratch/initial-order")"
printf '%s\n' \
    'One cache-warm APFS directory with 100,000 entries. Fresh processes and homes with stock bundle metadata.' \
    "Random starting order $initial_order. Eight pairs alternate AB and BA. There is no preliminary app launch." \
    'The first pair records the first observed launch of each executable. The second launch can benefit from shared system warm-up. Both executables were read during package checks.' \
    'Keep paired first-use observations separate from the median of later fresh-process pairs. System caches are left intact.' \
    'Toolbar timing observes direct controls and the actionable overflow button without opening the menu.' \
    'The usable proxy is the later of verified scrolling and observable toolbar affordances. It does not certify the action inventory.' \
    "A uses source $base. B uses the deferred Quick Look candidate $candidate. Non-main files match."
# Stream measurements in the owned process group so partial results survive timeouts.
run_owned bash -o pipefail -c '"$@" | tee "$0"' "$scratch/trials.log" \
    "$probe" --hosted-paired "$scratch" "$scratch/fixture" "$scratch/homes" "$initial_order"

python3 - "$scratch/trials.log" <<'PY_SUMMARY'
from pathlib import Path
from statistics import median
from sys import argv
import csv
import re

log = Path(argv[1]).read_text().splitlines()
header = next(line for line in log if line.startswith("trial,accessible_window_s"))
rows = list(csv.DictReader([header] + [line for line in log if re.match(r"^\d+,", line)]))
arms = {}
for line in log:
    match = re.match(r"^trial=(\d+) pair=(\d+) position=(\d+) arm=([AB]) ", line)
    if match:
        trial, pair, position, arm = match.groups()
        arms[trial] = (int(pair), int(position), arm)
by_pair = {}
for row in rows:
    pair, position, arm = arms[row["trial"]]
    by_pair.setdefault(pair, {})[arm] = row | {"position": position}
if set(by_pair) != set(range(1, 9)) or any(set(pair) != {"A", "B"} for pair in by_pair.values()):
    raise SystemExit("Expected eight complete timed pairs")
for metric in ("accessible_window_s", "visible_file_s", "scroll_confirmed_s", "toolbar_affordances_s", "usable_proxy_s", "full_rows_s"):
    first = {arm: by_pair[1][arm][metric] or "unobserved" for arm in ("A", "B")}
    later = [(float(by_pair[pair]["A"][metric]), float(by_pair[pair]["B"][metric]))
             for pair in range(2, 9) if by_pair[pair]["A"][metric] and by_pair[pair]["B"][metric]]
    prefix = f"summary {metric} first_A={first['A']} first_B={first['B']} later_complete_pairs={len(later)}/7"
    if not later:
        print(prefix)
        continue
    median_a = median(a for a, _ in later)
    median_b = median(b for _, b in later)
    delta = median(b - a for a, b in later)
    wins = sum(b < a for a, b in later)
    print(f"{prefix} median_A={median_a:.6f} median_B={median_b:.6f} "
          f"median_paired_B_minus_A={delta:.6f} later_B_faster={wins}/{len(later)}")
for arm in "AB":
    first = by_pair[1][arm]
    print(f"first_use arm={arm} position={first['position']} "
          f"window={first['accessible_window_s']} scroll={first['scroll_confirmed_s']} full={first['full_rows_s']}")
    launches = [entry[arm] for entry in by_pair.values()]
    print(f"threshold arm={arm} scroll_under_1s="
          f"{sum(float(row['scroll_confirmed_s']) < 1 for row in launches)}/8 "
          f"window_under_1_5s={sum(float(row['accessible_window_s']) < 1.5 for row in launches)}/8")
for position in (1, 2):
    pairs = [by_pair[pair] for pair in range(2, 9) if by_pair[pair]["B"]["position"] == position]
    for metric in ("accessible_window_s", "scroll_confirmed_s", "full_rows_s"):
        deltas = [float(pair["B"][metric]) - float(pair["A"][metric]) for pair in pairs]
        print(f"repeat_B_position={position} metric={metric} paired_B_minus_A={median(deltas):.6f} "
              f"B_faster={sum(delta < 0 for delta in deltas)}/{len(deltas)}")
PY_SUMMARY

# Measure the permanent probe after the paired trial, using the exact stock bundle.
permanent="$repo/prototypes/mac-shell/Checks/ListingPerformance/main.swift"
test "$(git hash-object "$permanent")" = 34f52ede8a71d38bf3fec77644306c63505db305
mkdir "$scratch/final-probe-homes"
ln -s "$scratch/fixture" "$scratch/final-fixture-alias"
run_owned swiftc -O -parse-as-library -module-cache-path "$scratch/module-cache" \
    "$permanent" -o "$scratch/final-listing-probe"
run_owned bash -o pipefail -c '"$@" | tee "$0"' "$scratch/final-receipt.log" \
    "$scratch/final-listing-probe" "$stock" "$scratch/final-fixture-alias" "$scratch/final-probe-homes" 3
python3 - "$scratch/final-receipt.log" <<'PY_RECEIPT'
from csv import DictReader
from pathlib import Path
from sys import argv

with Path(argv[1]).open() as receipt:
    rows = list(DictReader(receipt))
assert [row["trial"] for row in rows] == ["1", "2", "3"], rows
for row in rows:
    timestamps = [float(row[m]) for m in ("accessible_window_s", "visible_file_s", "scroll_confirmed_s", "full_rows_s")]
    assert timestamps == sorted(timestamps) and row["before_scroll"] != row["after_scroll"], row
print("The permanent probe confirmed scrolling and all rows in three exact-fixture trials.")
PY_RECEIPT
