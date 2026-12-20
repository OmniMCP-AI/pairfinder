#!/bin/bash
set -euo pipefail

configuration=debug
cargo_profile=dev
if [[ ${1:-} == "--release" ]]; then
    configuration=release
    cargo_profile=release
    shift
fi
if [[ $# -ne 1 ]]; then
    printf 'Usage: bash %s [--release] EXISTING_DESTINATION_DIRECTORY\n' "$0" >&2
    exit 2
fi

shell_root="$(cd "$(dirname "$0")" && pwd -P)"
project_root="$(cd "$shell_root/../.." && pwd -P)"
destination="$(cd -- "$1" && pwd -P)"
app="$destination/PairFinder.app"
if [[ -e "$app" || -L "$app" ]]; then
    printf 'An entry already exists at %s\n' "$app" >&2
    exit 1
fi

scratch="$(mktemp -d "$destination/.pairfinder-build.XXXXXX")"
trap 'find "$scratch" -depth -delete' EXIT
contents="$scratch/Contents"
mkdir -p "$contents/MacOS" "$contents/Resources/Helpers"

(
    cd "$project_root"
    CARGO_TARGET_DIR="$scratch/rust" cargo build --profile "$cargo_profile" --bins
)
swift build --package-path "$shell_root" --scratch-path "$scratch/swift" --configuration "$configuration" --product MacShellSpike
swift_products="$(swift build --package-path "$shell_root" --scratch-path "$scratch/swift" --configuration "$configuration" --show-bin-path)"

cp "$shell_root/Info.plist" "$contents/Info.plist"
cp "$swift_products/MacShellSpike" "$contents/MacOS/PairFinder"
for helper in "$scratch/rust/$configuration"/pairfinder-*; do
    if [[ -f "$helper" && -x "$helper" ]]; then
        cp "$helper" "$contents/Resources/Helpers/"
    fi
done
test -x "$contents/Resources/Helpers/pairfinder-list"
test -x "$contents/Resources/Helpers/pairfinder-compare"

# Reserve the name without replacing a bundle or following a symlink.
mkdir "$app"
if ! mv "$contents" "$app/Contents"; then
    rmdir "$app"
    exit 1
fi
printf '%s\n' "$app"
