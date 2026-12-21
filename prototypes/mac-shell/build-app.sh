#!/bin/bash
set -euo pipefail

configuration=debug
cargo_profile=dev
with_drive_create=false
release_candidate=false
usage() {
    printf 'Usage: bash %s [--release] [--with-drive-create] [--release-candidate COMPILER_RT_INPUT_DIRECTORY] EXISTING_DESTINATION_DIRECTORY\n' "$0" >&2
    exit 2
}
while [[ $# -gt 0 ]]; do
    case "$1" in
        --release) configuration=release; cargo_profile=release ;;
        --release-candidate)
            [[ $# -ge 2 && -n "$2" ]] || usage
            release_candidate=true
            configuration=release
            cargo_profile=release
            compiler_rt_input="$2"
            shift
            ;;
        --with-drive-create) with_drive_create=true ;;
        *) break ;;
    esac
    shift
done
[[ $# -eq 1 ]] || usage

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

if "$release_candidate"; then
    if [[ "$(uname -s)" != Darwin || "$(uname -m)" != arm64 ]]; then
        printf 'The release candidate requires native arm64 macOS.\n' >&2
        exit 1
    fi
    compiler_rt_input="$(cd -- "$compiler_rt_input" && pwd -P)"
    runtime="$scratch/compiler-rt"
    runtime_notice="$contents/Resources/LLVM-Compiler-RT"
    mkdir "$runtime" "$runtime_notice"
    for name in os_version_check.c LICENSE.TXT; do
        if [[ ! -f "$compiler_rt_input/$name" || ! -r "$compiler_rt_input/$name" ]]; then
            printf 'Missing compiler-rt input: %s\n' "$compiler_rt_input/$name" >&2
            exit 1
        fi
        cp "$compiler_rt_input/$name" "$runtime/"
    done
    # Files from swiftlang/llvm-project at 903b9faaae5c43ecc9b7e33f8db9c94c7429374a.
    if ! (cd "$runtime" && shasum -a 256 -c <<'SUMS'
37accdfb259f9228c1e5049e8bc3dcc2c996fa17c7fda542eed977237af71a9e  os_version_check.c
1a8f1058753f1ba890de984e48f0242a3a5c29a6a8f2ed9fd813f36985387e8d  LICENSE.TXT
SUMS
    ); then
        printf 'Compiler-rt inputs must match the pinned public source and license.\n' >&2
        exit 1
    fi
    cp "$runtime/LICENSE.TXT" "$runtime_notice/"
    runtime_object="$runtime/os_version_check.public.o"
    link_map="$scratch/swift-release.map"
    sdk="$(xcrun --sdk macosx --show-sdk-path)"
    xcrun --sdk macosx clang -target arm64-apple-macos13.0 -isysroot "$sdk" -O2 \
        -c "$runtime/os_version_check.c" -o "$runtime_object"
fi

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
        if "$release_candidate"; then exit 1; fi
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
        if "$release_candidate"; then exit 1; fi
    fi

    rust_docs="$rust_sysroot/share/doc/rust"
    rust_copyright="$rust_docs/COPYRIGHT-library.html"
    rust_licenses=("$rust_docs/licenses/"{Apache-2.0,BSD-2-Clause,LLVM-exception,MIT,Unicode-3.0}.txt)
    for notice in "$rust_copyright" "${rust_licenses[@]}"; do
        if [[ ! -f "$notice" || ! -r "$notice" || ! -s "$notice" ]]; then
            printf 'Rust standard-library notices are incomplete in the build sysroot. Check %s before distribution.\n' \
                "${notice##*/}" >&2
            if "$release_candidate"; then exit 1; fi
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
swift_build=(swift build --package-path "$shell_root" --scratch-path "$scratch/swift" --configuration "$configuration")
if "$release_candidate"; then
    swift_build=(xcrun --sdk macosx "${swift_build[@]}")
    "${swift_build[@]}" --product MacShellSpike \
        -Xlinker "$runtime_object" -Xlinker -map -Xlinker "$link_map"
    if ! RUNTIME_OBJECT="$runtime_object" awk '
        /^# Object files:$/ { table = "objects"; next }
        /^# Sections:$/ { table = ""; next }
        /^# Symbols:$/ { table = "symbols"; next }
        /^# Dead Stripped Symbols:$/ { table = ""; next }
        table == "objects" && /^[[:space:]]*\[[[:space:]]*[0-9]+\]/ {
            if ($0 ~ /\.a\(.+\)[[:space:]]*$/) archives++
            path = $0
            sub(/^[[:space:]]*\[[[:space:]]*[0-9]+\][[:space:]]+/, "", path)
            if (path == ENVIRON["RUNTIME_OBJECT"]) {
                objects++
                object_index = $0
                sub(/^[[:space:]]*\[[[:space:]]*/, "", object_index)
                sub(/\].*$/, "", object_index)
            }
        }
        table == "symbols" && /\][[:space:]]+___isPlatformVersionAtLeast$/ {
            symbols++
            symbol_index = $0
            sub(/^.*\[[[:space:]]*/, "", symbol_index)
            sub(/\].*$/, "", symbol_index)
        }
        END { exit !(objects == 1 && symbols == 1 && object_index == symbol_index && archives == 0) }
    ' "$link_map"; then
        printf 'Swift link map must assign the live availability symbol to the public compiler-rt object and contain zero static archive members.\n' >&2
        exit 1
    fi
    printf 'Verified the public compiler-rt availability symbol and zero static archive members in the Swift link map.\n'
else
    "${swift_build[@]}" --product MacShellSpike
fi
swift_products="$("${swift_build[@]}" --show-bin-path)"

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
