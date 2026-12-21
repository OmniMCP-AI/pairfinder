#!/bin/bash
set -euo pipefail
shopt -s nullglob
export LC_ALL=C

helper="$1"
notices="$2"
scratch="$3"

fail() {
    printf 'Drive helper notices: %s\n' "$*" >&2
    exit 1
}

copy_notice() {
    local source="$1" destination="$2"
    [[ -f "$source" && -s "$source" ]] || fail "Missing notice at $source"
    mkdir -p "$(dirname "$destination")"
    cp "$source" "$destination"
}

go_root="$(go env GOROOT)"
go_version="$(go env GOVERSION)"
mkdir -p "$notices"
go version -m "$helper" > "$scratch/drive-build-info"
awk -v version="$go_version" '
    NR == 1 { if ($NF != version) exit 1; print version; next }
    { print }
' "$scratch/drive-build-info" > "$notices/BUILD-INFO.txt" ||
    fail "The helper does not report the selected Go toolchain ($go_version)"

# Compare what is recorded in the binary with the cached source for this build.
go list -mod=readonly -deps -f \
    '{{if .Standard}}{{printf "std\t%s" .ImportPath}}{{range .GoFiles}}{{printf "\t%s" .}}{{end}}{{else}}{{with .Module}}{{if and (not .Main) (not .Replace)}}{{printf "dep\t%s\t%s\t%s" .Path .Version .Dir}}{{end}}{{end}}{{end}}' \
    . > "$scratch/drive-packages"
awk -F '\t' '$1 == "dep" && NF == 4 { print $2 "\t" $3 "\t" $4 }' \
    "$scratch/drive-packages" | sort -u > "$scratch/drive-module-sources"
awk -F '\t' '$2 == "dep" { print $3 "\t" $4 }' \
    "$notices/BUILD-INFO.txt" | sort -u > "$scratch/drive-binary-modules"
cut -f1,2 "$scratch/drive-module-sources" > "$scratch/drive-source-modules"
[[ -s "$scratch/drive-binary-modules" ]] || fail 'No dependencies in the helper build information'
diff -u "$scratch/drive-binary-modules" "$scratch/drive-source-modules" ||
    fail 'Binary dependency versions differ from the selected module sources'
go mod verify >/dev/null

while IFS=$'\t' read -r module version source; do
    destination="$notices/modules/$module@$version"
    licenses=("$source"/{LICENSE*,LICENCE*,COPYING*,UNLICENSE*})
    [[ ${#licenses[@]} -gt 0 ]] || fail "No root license for $module@$version"
    for file in "${licenses[@]}" "$source"/{NOTICE*,COPYRIGHT*,PATENTS*}; do
        copy_notice "$file" "$destination/${file##*/}"
    done
    if [[ -f "$source/AUTHORS" ]]; then
        copy_notice "$source/AUTHORS" "$destination/AUTHORS"
    fi
    if [[ "$module" == google.golang.org/api ]]; then
        nested=internal/third_party/uritemplates/LICENSE
        copy_notice "$source/$nested" "$destination/$nested"
    fi
done < "$scratch/drive-module-sources"

toolchain="$notices/toolchain/$go_version"
for file in LICENSE PATENTS; do
    copy_notice "$go_root/$file" "$toolchain/$file"
done

# Standard-library vendor packages have Go's versions, independently of go.mod.
awk -F '\t' '$1 == "std" && $2 ~ /^vendor\// { sub(/^vendor\//, "", $2); print $2 }' \
    "$scratch/drive-packages" > "$scratch/drive-vendor-packages"
if [[ -s "$scratch/drive-vendor-packages" ]]; then
    awk '
        FNR == NR { wanted[$1] = 1; next }
        /^# / { module = $2; version = $3; next }
        $0 in wanted { print module "\t" version; delete wanted[$0] }
        END { for (package in wanted) { print package > "/dev/stderr"; missing = 1 }; exit missing }
    ' "$scratch/drive-vendor-packages" "$go_root/src/vendor/modules.txt" |
        sort -u > "$toolchain/VENDOR-MODULES.txt" ||
        fail "Standard-library vendor packages are missing from $go_root/src/vendor/modules.txt"
    while IFS=$'\t' read -r module version; do
        path="src/vendor/$module"
        copy_notice "$go_root/$path/LICENSE" "$toolchain/$path/LICENSE"
        for file in "$go_root/$path"/{NOTICE*,COPYRIGHT*,PATENTS*}; do
            copy_notice "$file" "$toolchain/$path/${file##*/}"
        done
    done < "$toolchain/VENDOR-MODULES.txt"
fi

# Preserve the identified source-header attributions from the selected files.
awk -F '\t' '$1 == "std" && ($2 == "math" || $2 == "internal/profile" ||
    $2 == "crypto/internal/fips140/edwards25519" || $2 == "crypto/internal/fips140/aes") {
        for (i = 3; i <= NF; i++) print "src/" $2 "/" $i
    }' "$scratch/drive-packages" | sort -u > "$scratch/drive-attribution-sources"
while IFS= read -r path; do
    awk -v path="$path" '
        /^\/\/ Copyright.*Sun Microsystems/            { end = "is preserved[.]$" }
        /^\/\/ Copyright.*Stephen L[.] Moshier/         { end = "moshier@" }
        /^\/\/ Copyright 2014 Google Inc[.]/            { end = "limitations under the License[.]$" }
        /^\/\/.*Copyright.*The fiat-crypto Authors/     { end = "POSSIBILITY OF SUCH DAMAGE[.]$" }
        /^\/\/.*@author Vincent Rijmen/                 { end = "POSSIBILITY OF SUCH DAMAGE[.]$" }
        end && !/^\/\// { exit 1 }
        end && /^\/\// {
            if (!started++) print path
            print
            if ($0 ~ end) { end = ""; print ""; exit }
        }
        END { if (end) exit 1 }
    ' "$go_root/$path" || fail "Could not delimit the attribution in $path"
done < "$scratch/drive-attribution-sources" > "$toolchain/SOURCE-ATTRIBUTIONS.txt"
if grep -q '^src/internal/profile/' "$toolchain/SOURCE-ATTRIBUTIONS.txt"; then
    copy_notice "$go_root/src/cmd/vendor/github.com/google/pprof/LICENSE" \
        "$toolchain/src/cmd/vendor/github.com/google/pprof/LICENSE"
fi
