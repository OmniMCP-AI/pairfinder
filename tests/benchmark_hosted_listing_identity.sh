#!/bin/bash
set -euo pipefail

[[ ${GITHUB_ACTIONS:-} == true && ${RUNNER_ENVIRONMENT:-} == github-hosted &&
   ${GITHUB_REPOSITORY:-} == OmniMCP-AI/pairfinder && ${RUNNER_ARCH:-} == ARM64 &&
   ${GITHUB_REF:-} == refs/heads/codex/pf10-native-listing-identity-diagnostic &&
   $(/usr/sbin/sysctl -n hw.model) == VirtualMac* && $(sw_vers -productVersion) == 26.* ]]
base=b5060081f4a69990979c33b20c6591182e932a37
probe_source=prototypes/mac-shell/Checks/ListingPerformance/main.swift
test "$(git rev-parse HEAD^^)" = "$base"
git diff --exit-code "$base" HEAD -- . \
    ":!$probe_source" ':!.github/workflows/core.yml' \
    ':!.github/workflows/hosted-native-listing-identity.yml' ':!tests/benchmark_hosted_listing_identity.sh'
sw_vers
sysctl hw.model hw.memsize hw.ncpu

scratch=$(mktemp -d /private/tmp/pairfinder-listing-identity.XXXXXX)
app="$scratch/PairFinder.app"
domain="ai.omnimcp.pfidentity.${scratch##*.}"
support="$HOME/Library/Application Support/PairFinder"
registration=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
owned_group=
launch_attempted=0

owned_app_pids() {
    ps -axo pid=,comm= | awk -v app="$app/Contents/" -v alias="${app#/private}/Contents/" \
        'index($2, app) == 1 || index($2, alias) == 1 {print $1}'
}

reap_group() {
    [[ -n $owned_group ]] || return 0
    if kill -0 -- "-$owned_group" 2>/dev/null; then
        kill -TERM -- "-$owned_group" 2>/dev/null || true
        sleep 0.2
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
    printf 'Still running process group %s\n' "$owned_group" >&2
    return 1
}

run_owned() {
    local status=0
    set -m
    "$@" &
    owned_group=$!
    set +m
    printf 'Owned process group %s for %s\n' "$owned_group" "$1" >&2
    wait "$owned_group" || status=$?
    reap_group || return 1
    return "$status"
}

cleanup() {
    local status=$? pid path
    trap - EXIT
    trap '' INT TERM
    reap_group || status=1
    for pid in $(owned_app_pids); do
        printf 'Stopping owned app PID %s\n' "$pid"
        kill -KILL "$pid" 2>/dev/null || true
    done
    for _ in {1..20}; do
        [[ -n $(owned_app_pids) ]] || break
        sleep 0.1
    done
    if [[ -n $(owned_app_pids) ]]; then
        printf 'Owned app processes still running: %s\n' "$(owned_app_pids)" >&2
        status=1
    fi
    if [[ $launch_attempted == 1 ]]; then
        "$registration" -u "$app" >/dev/null 2>&1 || status=1
        "$scratch/hosted-session" "$domain" "$app" || status=1
        defaults delete "$domain" >/dev/null 2>&1 || true
        defaults -currentHost delete "$domain" >/dev/null 2>&1 || true
        rm -rf -- "$HOME/Library/Preferences/$domain.plist" \
            "$HOME/Library/Preferences/ByHost/$domain".*.plist \
            "$HOME/Library/Saved Application State/$domain.savedState" "$support" || status=1
        for path in "$HOME/Library/Preferences/$domain.plist" \
            "$HOME/Library/Preferences/ByHost/$domain".*.plist \
            "$HOME/Library/Saved Application State/$domain.savedState" "$support"; do
            [[ ! -e $path && ! -L $path ]] || status=1
        done
        if defaults read "$domain" >/dev/null 2>&1 || defaults -currentHost read "$domain" >/dev/null 2>&1; then
            printf 'Fixture preferences still registered for %s\n' "$domain" >&2
            status=1
        fi
    fi
    find "$scratch" -depth -delete || status=1
    [[ ! -e $scratch && ! -L $scratch ]] || status=1
    printf 'Checked owned processes, registration and temporary paths for %s (status %s)\n' "$scratch" "$status"
    exit "$status"
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
printf 'Owned scratch %s, fixture identifier %s\n' "$scratch" "$domain"
[[ ! -e $support && ! -L $support ]]
if defaults read "$domain" >/dev/null 2>&1 || defaults -currentHost read "$domain" >/dev/null 2>&1; then
    printf 'Fixture preferences already registered for %s\n' "$domain" >&2
    exit 1
fi
mkdir "$scratch/tmp" "$scratch/fixture" "$scratch/wrong" \
    "$scratch/homes-exact" "$scratch/homes-exact-repeat" "$scratch/homes-baseline" \
    "$scratch/homes-candidate" "$scratch/homes-foreground" "$scratch/homes-foreground-repeat"
export TMPDIR="$scratch/tmp"
export CARGO_HOME="$scratch/cargo-home"
export CLANG_MODULE_CACHE_PATH="$scratch/clang-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$scratch/swift-manifest-cache"

cat > "$scratch/hosted-session.swift" <<'SWIFT'
import AppKit
import ApplicationServices
let workspace = NSWorkspace.shared
if CommandLine.arguments.count == 3 {
    let bundle = CommandLine.arguments[2]
    let registered = workspace.urlsForApplications(withBundleIdentifier: CommandLine.arguments[1])
        .contains { $0.resolvingSymlinksInPath().path == bundle }
    print("Fixture bundle still registered after cleanup: \(registered)")
    exit(registered ? 1 : 0)
}
let session = CGSessionCopyCurrentDictionary() as? [String: Any]
let unlocked = session?["kCGSSessionOnConsoleKey"] as? Bool == true &&
    session?["kCGSSessionScreenIsLocked"] as? Bool != true
print("Disposable hosted console unlocked=\(unlocked) accessibility_trusted=\(AXIsProcessTrusted())")
exit(unlocked && AXIsProcessTrusted() ? 0 : 1)
SWIFT
run_owned swiftc -module-cache-path "$scratch/modules" "$scratch/hosted-session.swift" -o "$scratch/hosted-session"
"$scratch/hosted-session"
if ! run_owned bash prototypes/mac-shell/build-app.sh --release "$scratch" > "$scratch/build.log" 2>&1; then
    tail -n 100 "$scratch/build.log" >&2
    exit 1
fi
awk '/owned process group|warning: stripping debug info|Rust .*notices are missing or incomplete/' "$scratch/build.log"
git show "$base:$probe_source" > "$scratch/baseline.swift"
python3 - "$scratch" "$domain" "$app" "$probe_source" <<'PY'
from pathlib import Path
import plistlib
from sys import argv

root, domain, app, candidate = Path(argv[1]), argv[2], Path(argv[3]), Path(argv[4])
plist = app / 'Contents/Info.plist'
bundle = plistlib.loads(plist.read_bytes())
bundle['CFBundleIdentifier'] = domain
bundle.pop('NSServices', None)
bundle.pop('CFBundleURLTypes', None)
plist.write_bytes(plistlib.dumps(bundle))

for index in range(100_000):
    name = f'entry-{index:05d}.txt'
    entry = root / 'fixture' / name
    entry.touch(exist_ok=False)
    (root / 'wrong' / name).hardlink_to(entry)
(root / 'fixture-alias').symlink_to(root / 'fixture', target_is_directory=True)
assert (root / 'fixture').stat().st_ino != (root / 'wrong').stat().st_ino

for source, arm in [(root / 'baseline.swift', 'baseline'), (candidate, 'candidate')]:
    code = source.read_text()
    request = 'workspace.open([fixture], withApplicationAt: app, configuration: config)'
    write = 'AXUIElementSetAttributeValue(scrollBar,'
    assert code.count(request) == code.count(write) == 1
    code = code.replace(request, 'workspace.open([fixture.deletingLastPathComponent().appendingPathComponent("wrong", isDirectory: true)], withApplicationAt: app, configuration: config)')
    code = code.replace(write, 'recordScrollWrite(scrollBar,')
    code += '''
private func recordScrollWrite(_ element: AXUIElement, _ attribute: CFString, _ value: CFTypeRef) -> AXError {
    fputs("Diagnostic observed a scrollbar write\\n", stderr)
    return AXUIElementSetAttributeValue(element, attribute, value)
}
'''
    (root / f'{arm}-wrong.swift').write_text(code)

receipt = '''
        if label == "Left pane location path" {
            let path: String? = value(element, "AXValue")
            fputs("Observed left field AXValue \\(String(reflecting: path))\\n", stderr)
        }
'''
dump_label = '        let label: String = value(element, "AXDescription") ?? ""\n'
code = candidate.read_text()
normal_activation = 'config.activates = false'
one_browser = '        guard windows.count == 1, let browser = windows.first else {\n'
assert code.count(dump_label) == code.count(normal_activation) == code.count(one_browser) == 1
final_window_receipt = '''
        fputs("Final AX window count \\(windows.count) for owned PID \\(String(describing: measuredApp?.processIdentifier))\\n", stderr)
'''
foreground = (code.replace(normal_activation, 'config.activates = true')
    .replace(dump_label, dump_label + receipt)
    .replace(one_browser, final_window_receipt + one_browser))
(root / 'exact-foreground.swift').write_text(foreground)
PY
for scenario in exact baseline-wrong candidate-wrong exact-foreground; do
    source="$scratch/$scenario.swift"
    [[ $scenario != exact ]] || source="$probe_source"
    run_owned swiftc -O -parse-as-library -module-cache-path "$scratch/modules" "$source" -o "$scratch/$scenario"
done

run_case() {
    local scenario=$1 fixture=$2 homes=$3 status=0
    run_owned "$scratch/$scenario" "$app" "$fixture" "$homes" 1 > "$scratch/$scenario.out" 2> "$scratch/$scenario.err" || status=$?
    printf '\nScenario %s exit %s\n' "$scenario" "$status"
    cat "$scratch/$scenario.out" "$scratch/$scenario.err"
    for _ in {1..30}; do
        [[ -n $(owned_app_pids) ]] || return "$status"
        sleep 0.1
    done
    return 90
}

launch_attempted=1
run_case baseline-wrong "$scratch/fixture" "$scratch/homes-baseline"
grep -E '^1,.*entry-.*entry-.*entry-' "$scratch/baseline-wrong.out"
grep 'Diagnostic observed a scrollbar write' "$scratch/baseline-wrong.err"
status=0
run_case candidate-wrong "$scratch/fixture" "$scratch/homes-candidate" || status=$?
[[ $status == 1 ]]
if grep '^1,' "$scratch/candidate-wrong.out" || grep 'Diagnostic observed a scrollbar write' "$scratch/candidate-wrong.err"; then
    printf 'Candidate timed or scrolled a different listing\n' >&2
    exit 1
fi
grep 'never showed the exact fixture' "$scratch/candidate-wrong.err"
valid=exact
if ! run_case exact "$scratch/fixture-alias" "$scratch/homes-exact" &&
   ! run_case exact "$scratch/fixture-alias" "$scratch/homes-exact-repeat"; then
    printf 'The unmodified background probe rejected both routing attempts. Checking the same gates with foreground activation only.\n'
    valid=exact-foreground
    run_case exact-foreground "$scratch/fixture-alias" "$scratch/homes-foreground" ||
        run_case exact-foreground "$scratch/fixture-alias" "$scratch/homes-foreground-repeat"
fi
python3 - "$scratch/$valid.out" <<'PY'
import csv
from pathlib import Path
from sys import argv

rows = list(csv.DictReader(Path(argv[1]).open()))
assert len(rows) == 1, rows
row = rows[0]
times = [float(row[name]) for name in ('accessible_window_s', 'visible_file_s', 'scroll_confirmed_s', 'full_rows_s')]
assert times == sorted(times), row
assert row['before_scroll'] != row['after_scroll'], row
print('Verified timing order, confirmed scroll, and complete rows at the normalized exact fixture after rejecting the wrong fixture without a scroll write.')
PY
printf 'Positive receipt mode: %s\n' "$valid"
