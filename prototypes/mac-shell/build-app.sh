#!/bin/bash
set -euo pipefail

configuration=debug
cargo_profile=dev
with_drive_create=false
while [[ $# -gt 0 ]]; do
    case "$1" in
        --release) configuration=release; cargo_profile=release ;;
        --with-drive-create) with_drive_create=true ;;
        *) break ;;
    esac
    shift
done
if [[ $# -ne 1 ]]; then
    printf 'Usage: bash %s [--release] [--with-drive-create] EXISTING_DESTINATION_DIRECTORY\n' "$0" >&2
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
if "$with_drive_create" && ! command -v go >/dev/null; then
    printf 'Go 1.26 or later is required to build with --with-drive-create.\n' >&2
    exit 1
fi

scratch="$(mktemp -d "$destination/.pairfinder-build.XXXXXX")"
trap 'find "$scratch" -depth -delete' EXIT
contents="$scratch/Contents"
notices="$shell_root/CARGO-THIRD-PARTY-NOTICES.txt"
mkdir -p "$contents/MacOS" "$contents/Resources/Helpers"

if "$with_drive_create"; then
    (
        cd "$project_root/connectors/drive-create"
        export GOTOOLCHAIN=local GOWORK=off GOFLAGS='' CGO_ENABLED=0 GOOS=darwin
        GOARCH="$(go env GOHOSTARCH)"
        export GOARCH
        drive_helper="$contents/Resources/Helpers/pairfinder-drive-create"
        go build -mod=readonly -o "$drive_helper" .
        bash "$shell_root/copy-drive-create-notices.sh" "$drive_helper" \
            "$contents/Resources/Go-Drive-Create" "$scratch"
    )
    test -x "$contents/Resources/Helpers/pairfinder-drive-create"
fi

icon_source="$project_root/assets/brand/pairfinder-icon-v2-dark-1024.png"
iconset="$scratch/PairFinder.iconset"
mkdir "$iconset"
for size in 16 32 128 256 512; do
    icon_name="icon_${size}x${size}"
    retina_size=$((size * 2))
    sips -z "$size" "$size" "$icon_source" --out "$iconset/$icon_name.png" >/dev/null
    sips -z "$retina_size" "$retina_size" "$icon_source" --out "$iconset/$icon_name@2x.png" >/dev/null
done
iconutil -c icns "$iconset" -o "$contents/Resources/PairFinder.icns"

(
    cd "$project_root"
    export CARGO_TARGET_DIR="$scratch/rust"
    cargo build --locked --profile "$cargo_profile" --bins
    # Compare the default build graph with the crate entries in the notice file.
    cargo tree --locked --offline --edges normal,build --prefix none --no-dedupe \
        --format '{p} | {l}' |
        sed '1d' | LC_ALL=C sort -u > "$scratch/cargo-inventory"

    # Query the same compiler and flags Cargo used to build the helpers.
    if ! rust_sysroot="$(cargo rustc --quiet --locked --offline --profile "$cargo_profile" \
        --bin pairfinder-list -- --print sysroot)" || [[ "$rust_sysroot" != /* ]]; then
        printf 'Could not locate the Rust build sysroot. Verify Rust notices before distribution.\n' >&2
        exit 0
    fi
    rust_notices="$contents/Resources/Rust-Standard-Library"
    builtins_source="$rust_sysroot/lib/rustlib/src/rust/library/compiler-builtins"
    builtins_license="$builtins_source/LICENSE.txt"
    libm_license="$builtins_source/libm/LICENSE.txt"
    if [[ -f "$builtins_license" && -r "$builtins_license" && -s "$builtins_license" &&
          -f "$libm_license" && -r "$libm_license" && -s "$libm_license" ]]; then
        builtins_notices="$rust_notices/compiler-builtins"
        mkdir -p "$builtins_notices/libm"
        cp "$builtins_license" "$builtins_notices/"
        cp "$libm_license" "$builtins_notices/libm/"
    else
        printf 'Rust compiler-builtins notices are missing or incomplete. Check the matching rust-src component before distribution.\n' >&2
    fi

    rust_docs="$rust_sysroot/share/doc/rust"
    rust_copyright="$rust_docs/COPYRIGHT-library.html"
    rust_licenses=("$rust_docs/licenses/"{Apache-2.0,BSD-2-Clause,LLVM-exception,MIT,Unicode-3.0}.txt)
    for notice in "$rust_copyright" "${rust_licenses[@]}"; do
        if [[ ! -f "$notice" || ! -r "$notice" || ! -s "$notice" ]]; then
            printf 'Rust standard-library notices are incomplete in the build sysroot. Check %s before distribution.\n' \
                "${notice##*/}" >&2
            exit 0
        fi
    done
    mkdir -p "$rust_notices/licenses"
    cp "$rust_copyright" "$rust_notices/"
    cp "${rust_licenses[@]}" "$rust_notices/licenses/"
)
sed -n 's/^Crate: //p' "$notices" > "$scratch/notice-inventory"
if ! diff -u "$scratch/notice-inventory" "$scratch/cargo-inventory"; then
    printf 'Update %s for the locked macOS Cargo build.\n' "$notices" >&2
    exit 1
fi
swift build --package-path "$shell_root" --scratch-path "$scratch/swift" --configuration "$configuration" --product MacShellSpike
swift_products="$(swift build --package-path "$shell_root" --scratch-path "$scratch/swift" --configuration "$configuration" --show-bin-path)"

cp "$shell_root/Info.plist" "$contents/Info.plist"
cp "$swift_products/MacShellSpike" "$contents/MacOS/PairFinder"
cp "$project_root/LICENSE" "$notices" "$contents/Resources/"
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
