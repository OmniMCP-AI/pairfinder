#!/bin/bash
set -euo pipefail

[[ ${GITHUB_ACTIONS:-} == true && ${RUNNER_ENVIRONMENT:-} == github-hosted &&
   ${GITHUB_REPOSITORY:-} == OmniMCP-AI/pairfinder && ${RUNNER_ARCH:-} == ARM64 &&
   ${GITHUB_REF:-} == refs/heads/codex/pf10-native-listing-identity-diagnostic &&
   $(/usr/sbin/sysctl -n hw.model) == VirtualMac* && $(sw_vers -productVersion) == 26.* ]]
base=1001c6a5505e26abd0a4a88e4658fe9be551581e
probe_source=prototypes/mac-shell/Checks/FolderLaunchLifecycle/main.swift
git merge-base --is-ancestor "$base" HEAD
git diff --exit-code "$base" HEAD -- . \
    ":!$probe_source" ':!tests/benchmark_hosted_listing_identity.sh' ':!.github/workflows/hosted-native-listing-identity.yml' \
    ':!prototypes/mac-shell/Checks/ListingPerformance/main.swift' \
    ':!prototypes/mac-shell/Sources/MacShellSpike/DesktopFolderOpen.swift' \
    ':!prototypes/mac-shell/Sources/MacShellSpike/MacShellSpike.swift'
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
mkdir "$scratch/tmp" "$scratch/fixture"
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
python3 - "$domain" "$app" "$scratch/fixture" <<'PYTHON'
from pathlib import Path
import plistlib
from sys import argv

domain, app, folder = argv[1], Path(argv[2]), Path(argv[3])
plist = app / "Contents/Info.plist"
bundle = plistlib.loads(plist.read_bytes())
bundle["CFBundleIdentifier"] = domain
bundle.pop("NSServices", None)
bundle.pop("CFBundleURLTypes", None)
plist.write_bytes(plistlib.dumps(bundle))

for index in range(100_000):
    (folder / f"entry-{index:05d}.txt").touch(exist_ok=False)
PYTHON
run_owned swiftc -O -parse-as-library -module-cache-path "$scratch/modules" "$probe_source" -o "$scratch/folder-launch-probe"

launch_attempted=1
result=0
for arm in passiveCold-1 passiveCold-2 passiveCold-3 foregroundCold-1 plainThenWarm-1; do
    printf '\nScenario %s\n' "$arm"
    home="$scratch/$arm"
    mkdir "$home"
    trace="$home/launch-events"
    touch "$trace"
    status=0
    run_owned "$scratch/folder-launch-probe" "$app" "$scratch/fixture" "$home" "${arm%-*}" "$trace" || status=$?
    cat "$trace"
    if [[ $status != 0 ]] || ! grep -q ' didFinish ' "$trace" ||
        ! grep -q ' connect ' "$trace" || ! grep -q ' open count=1 ' "$trace"; then
        printf 'Missing expected diagnostic points in case %s (probe status %s)\n' "$arm" "$status" >&2
        result=1
    fi
    for _ in {1..30}; do
        [[ -n $(owned_app_pids) ]] || break
        sleep 0.1
    done
    [[ -z $(owned_app_pids) ]]
done
exit "$result"
