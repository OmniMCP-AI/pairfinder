# macOS shell prototype

The provisional SwiftUI shell browses two independent filesystem locations using
the Rust listing core. It is not yet a release-ready application. From the
repository root, build the adapter and run the shell:

```sh
cargo build --bins
swift run --package-path prototypes/mac-shell MacShellSpike
```

The shell finds `target/debug/pairfinder-list` relative to the current directory.
Set `PAIRFINDER_LIST` to an absolute adapter path to run it elsewhere. Each pane
has an editable path, back and forward history, parent, refresh and `/Volumes`
buttons. Tab switches panes, arrows move through rows, Return or Command-O opens
the selection, and Command-Left/Right, Command-Up and Command-R navigate or
refresh the active pane. Command-L focuses its location field. Return opens the
typed path, and Escape discards the edit and returns focus to the rows.
Double-click also opens a selection. Directory reads
run outside the UI process; failures appear in the affected pane. A newer request
supersedes a slower result. Filenames that cannot be represented as UTF-8 are
shown in hexadecimal; their original bytes are retained for opening and history.

### Native pane and file command check

On an Apple M4 Mac mini running macOS 27.2.1 (26B131), a packaged build
based on `6dd0744` browsed two disposable local trees. Tab moved the accent
outline, **Active** heading and native keyboard focus between the panes.
Up and Down moved the selected row in each pane while preserving the other
selection. Command-O and Return opened child folders. Interleaved Back and
Forward shortcuts changed only the active pane's path. A permission-denied
listing appeared on the right while the left still listed and navigated.
Separate loopback SMB checks covered disconnect, remount, and continued
keyboard response during a stalled listing. [Stalled SMB check](#stalled-smb-check)

The macOS accessibility tree exposed named Left and Right tables with
readable filenames and selected rows. The original path fields both reported
“Location path.” The retest exposed distinct names for the two fields and
confirmed that Command-L focused the named field in the active pane. Space
opened and closed the selected text file's preview. **Reveal in Finder** in
the native context menu selected that file in Finder. **Open With…** listed a
compatible handler, and Escape closed the review without opening the file or
changing its default handler.

In a separate live check, **Open** launched the default TextEdit app for a
disposable text file. **Open With…** opened a disposable Markdown file in
TextEdit while VS Code remained its system default. A file with no compatible
app showed the empty-candidate message. Both open commands reported a stale
path after an external rename and preserved the renamed file. The native
Services menu delivered both selected file URLs to a disposable receiving app
and preserved the original file bytes. [Issue #28](https://github.com/OmniMCP-AI/pairfinder/issues/28) · [PR verification](https://github.com/OmniMCP-AI/pairfinder/pull/60#verification)

**Open With…** rechecks the file identity captured when listing compatible
apps. A replacement file or a link retargeted to a different file requires a
fresh selection. Ordinary edits to the selected file remain eligible. The pane
menu disables **Open** and **Open With…** for items listed as unsupported.
Both commands check that the current path resolves to a regular file before a
macOS app handoff. A Swift fixture replaces a regular file with a named pipe
and verifies that checks for both the original path and a symlink to it fail.

On the same Mac, a separate packaged build opened the native **Share…** picker
for a disposable text file and displayed AirDrop, Messages, and Notes. Escape
dismissed the picker without choosing a destination. The file contents,
clipboard, and default file and folder handlers were unchanged. The file menu
omitted Share and file Services for a named pipe, a broken symlink, and a
selection containing both the text file and the named pipe.

The initial file row exposed no accessibility actions, so the check opened its
context menu with a pointer click and invoked the menu items through
accessibility. File rows now implement AppKit's show-menu accessibility action
using the same context menu as the pointer. The hosted AppKit test invokes the
action on a selected row and on an unselected row. It verifies that the menu
targets the full selection or the requested file respectively and preserves
the selection.

A hosted AppKit test checks that pane rows expose their filenames and the item
kinds “Folder,” “File,” and “Unsupported item.” It covers extensionless names
and checks the labels, selection, and menu target after reordering the listing.

On the same Mac at `8413616`, real macOS Pinyin keystrokes entered a Chinese
candidate in the Left pane filename filter. Space committed the candidate and
only the matching file remained listed. The check preserved the input source
and fixture files.

On 2026-12-24, 47 selected native Swift tests passed at `ca51e65` on an
Apple M4 Mac mini running macOS 27.3.1. The AppKit tests verified accessible row
names and item kinds after a reorder and exercised the show-menu accessibility
action for selected and unselected rows. A stale selection was rejected before
menu presentation. The AppKit checks ran in-process. Spoken navigation and
the VoiceOver keyboard path still need the live screen-reader check.
[Pane accessibility tests](Tests/MacShellSpikeTests/PaneServicesTests.swift)

In a later packaged test with disposable files in both panes, Tab and Command-L
focused the Right pane and its location field. Sending Apple's Command-F5
shortcut through the authorized macOS keyboard interface left VoiceOver off.
The VoiceOver launch agent showed zero runs and no process started. The check
restored the original foreground app and verified the original sound settings.
The desktop locked before the follow-up window check, which stopped at
preflight. VoiceOver speech, navigation, and opening a file row's menu with
VO-Shift-M still need a live check.
[Apple's VoiceOver activation instructions](https://support.apple.com/guide/voiceover/turn-voiceover-on-or-off-vo2682/10/mac/27)

## Open folders from macOS

Build a self-contained local app in an existing directory. The build places the
Rust adapters inside the bundle and leaves an existing PairFinder.app in place.

```sh
mkdir -p ./target/macos
bash prototypes/mac-shell/build-app.sh ./target/macos
open -a "$PWD/target/macos/PairFinder.app" "$PWD/docs"
open -a "$PWD/target/macos/PairFinder.app" "$PWD/docs" "$PWD/prototypes"
```

Pass `--release` before the destination directory to build an optimized app
and optimized Rust adapters for performance checks.
For the optimized Apple Silicon build with the public compiler runtime and
required notices, use the [release candidate mode](#public-source-runtime-release-candidate).

The packager copies the [project license](../../LICENSE) to `Contents/Resources/LICENSE`.

The default developer bundle builds without Go. To enable new Google Drive relay
copies in a local developer bundle, add `--with-drive-create` and build with Go
1.26 or later. The packager builds the pinned helper into
`Contents/Helpers/` and PairFinder finds it there automatically.
Running the resulting bundle requires no Go toolchain.

The opt-in bundle also includes `Contents/Resources/Go-Drive-Create/`.
`BUILD-INFO.txt` records the helper's toolchain and linked module versions and
checksums. `modules/` holds license and notice files from those verified module
sources by path and version. `toolchain/` holds the matching Go license and
patent grant, the selected standard-library vendor notices, and identified
source-header attributions. The Go 1.26.0 Apple Silicon build records 60 of the
61 module requirements. The remaining entry is the Linux procfs module.
Review this inventory and embedded third-party content before distribution,
and audit the notice set when the Go toolchain or module versions change.
[PairFinder distribution terms](https://github.com/OmniMCP-AI/pairfinder/issues/2)

The bundle includes `Contents/Resources/CARGO-THIRD-PARTY-NOTICES.txt` for
the default Rust helper build. The locked Apple Silicon and Intel build graphs
currently use the same crates. The packager checks the notice inventory against
Cargo after building the helpers.

When the check identifies a change, review the affected crates in the
[notice file](CARGO-THIRD-PARTY-NOTICES.txt). Take the license, copyright, and
notice text from the locked crate archive or, when absent there, from the
upstream revision recorded in its `.cargo_vcs_info.json`. Preserve the source
and text in the file and keep the crate entries in `LC_ALL=C` order. Check the
default graph for both `aarch64-apple-darwin` and `x86_64-apple-darwin` using
`cargo tree --locked --edges normal,build --target <target>`.

The packager asks Cargo for the sysroot it used to build the helpers. It copies
Rust's `COPYRIGHT-library.html` and the Apache-2.0, BSD-2-Clause, MIT, Unicode-3.0,
and LLVM-exception texts into `Contents/Resources/Rust-Standard-Library/`. The
official Rust compiler component supplies these files. If the selected toolchain
lacks them, the packager warns and completes the local build.

Before distributing the app, run `rustc --version --verbose` with the same
compiler Cargo used and record its output along with the build sysroot path.
The release ZIP verifier compares the bundled notices against that sysroot.
Review the notice set when the toolchain changes.
[Rust copyright notices](https://github.com/rust-lang/rust/blob/main/COPYRIGHT)

The Rust 1.98 Apple Silicon helpers also linked `compiler_builtins`. When the
build sysroot contains `rust-src`, the packager copies `LICENSE.txt` and
`libm/LICENSE.txt` from `lib/rustlib/src/rust/library/compiler-builtins/` into
`Contents/Resources/Rust-Standard-Library/compiler-builtins/`. These files
include the compiler-rt and libm attributions. A local build warns and continues
if the pair is unavailable.

For distribution, install `rust-src` for the build toolchain before packaging
with `rustup component add rust-src --toolchain <build-toolchain>`. For toolchains
without that component, provide the two files from `library/compiler-builtins/`
at the recorded Rust commit under the same build sysroot paths. Keep the matching
source files available for the ZIP audit.
[Rust 1.98 compiler-builtins license](https://github.com/rust-lang/rust/blob/1.98.0/library/compiler-builtins/LICENSE.txt)
· [Rust 1.98 libm license](https://github.com/rust-lang/rust/blob/1.98.0/library/compiler-builtins/libm/LICENSE.txt)

Issue 2 tracks the Apple SDK terms raised by the pinned objc2 sources and
the distribution review for the Xcode runtime object recorded below.
[objc2 licensing](https://github.com/madsmtm/objc2/blob/7b1abfd750a2cacaea71d6a56ecfb83cb7de560b/LICENSE.md)
· [Xcode and Apple SDKs agreement](https://www.apple.com/legal/sla/docs/xcode.pdf)
· [PairFinder distribution terms](https://github.com/OmniMCP-AI/pairfinder/issues/2)

### Apple inputs in the macOS developer bundle

An offline `build-app.sh --release` build at
`98fe2310d972a82e3f8b69ffff9cd4cca2973915` used Xcode 27.0 (27A266a),
macOS SDK 27.0 (26A425), Apple Swift 6.4, Apple Clang 21.0.0, and
Cargo and Rust 1.98.0 on arm64 macOS 27.2.1 (26B131). The bundle contained
the Swift app, 18 Rust helper executables, the plist, the icon, the Cargo
notices, and six Rust notice files. The build sysroot lacked `rust-src` and
the packager warned that the two compiler-builtins notice files were missing.
The bundle contained no standalone SDK files, frameworks, libraries, or archives.

All 19 Mach-O executables were arm64 and recorded the `MACOS` platform and
linker version 27037.1 in `LC_BUILD_VERSION`. The Swift executable recorded
`minos 13.0` and `sdk 13.0`, and Swift compilation used the installed 27.0 SDK.
Every Rust helper recorded `minos 11.0` and `sdk 27.0`.

All direct dylib install names used absolute macOS system paths. Each binary
recorded `/usr/lib/dyld` as its loader.

- The Swift app loads AVFoundation, AppKit, AudioToolbox, CFNetwork, Combine,
  CoreFoundation, CoreGraphics, CoreMedia, CoreTransferable, CryptoKit,
  Foundation, ImageIO, NetFS, QuickLookUI, SwiftUI, and Vision from
  `/System/Library/Frameworks`. It also loads `libSystem.B.dylib` and
  `libobjc.A.dylib` from `/usr/lib`.
- Under `/usr/lib/swift`, the Swift app loads `libswiftAVFoundation`,
  `libswiftCore`, `libswiftCoreFoundation`, `libswiftCoreMedia`, `libswiftDarwin`,
  `libswiftDispatch`, `libswiftObjectiveC`, `libswiftUniformTypeIdentifiers`,
  `libswift_Concurrency`, `libswift_StringProcessing`, and `libswiftos` dylibs.
  It weak-links `libswiftAccelerate`, `libswiftCompression`, `libswiftCoreAudio`,
  `libswiftCoreImage`, `libswiftCoreMIDI`, `libswiftIOKit`, `libswiftMetal`,
  `libswiftOSLog`, `libswiftQuartzCore`, `libswiftQuickLookUI`, `libswiftSpatial`,
  `libswiftXPC`, and `libswiftsimd` from that directory.
- All 18 Rust helpers load CoreFoundation, CoreGraphics, Foundation, PDFKit,
  and Vision, plus `/usr/lib/libSystem.B.dylib`, `/usr/lib/libiconv.2.dylib`,
  and `/usr/lib/libobjc.A.dylib`.

The Swift app recorded `LC_RPATH` entries for `/usr/lib/swift`, `@loader_path`,
and `usr/lib/swift-6.2/macosx` under the local Xcode toolchain. Its link map
recorded one statically linked Xcode runtime object,
`os_version_check.c.o` from `usr/lib/clang/21/lib/darwin/libclang_rt.osx.a`
in the Xcode toolchain. The Rust helpers' link maps listed SDK text stubs
and showed no statically linked Xcode or Apple SDK objects.

The Xcode 27.0 arm64 runtime member and a build of the public Swift 6.4.0
LLVM source had the same 15 imported symbol names, three exported symbol
names and 409-byte string section. The rebuilt machine-code section differed.
The public source uses Apache-2.0 with the LLVM exception. The comparison
identifies a source candidate. The exact provenance and distribution terms
of the member from the Xcode archive remain under review in issue 2.
[Pinned source](https://github.com/swiftlang/llvm-project/blob/903b9faaae5c43ecc9b7e33f8db9c94c7429374a/compiler-rt/lib/builtins/os_version_check.c)
· [Source license](https://github.com/swiftlang/llvm-project/blob/903b9faaae5c43ecc9b7e33f8db9c94c7429374a/compiler-rt/LICENSE.TXT)
· [Runtime comparison](https://github.com/OmniMCP-AI/pairfinder/issues/2#compiler-runtime-source-comparison)

A hosted check verified the signature and Apple notarization of the official
Swift.org 6.4.0 package and extracted its arm64 runtime member without
installing the toolchain. The extracted object and the linked Xcode 27.0
object had different SHA-256 digests. The applicable terms of the linked
Xcode object remain part of the release review.
[Hosted comparison](https://github.com/OmniMCP-AI/pairfinder/actions/runs/50848943647/job/156940536406)
· [Runtime digests](https://github.com/OmniMCP-AI/pairfinder/issues/2#signed-swiftorg-package-comparison)

#### Public-source runtime link experiment

At `8d2c0d6`, an arm64 release link supplied the version-check object from
public Swift LLVM source at `903b9faaae5c43ecc9b7e33f8db9c94c7429374a`.
Xcode 27.0 (27A266a), Swift 6.4 and Clang 21.0.0 built both variants with a
macOS 13 deployment target. The stock link map assigned the live
`___isPlatformVersionAtLeast` symbol to `libclang_rt.osx.a(os_version_check.c.o)`.
The alternate assigned it to `os_version_check.public.o`. The alternate
Swift link map listed zero static archive members. Both builds listed the
same dynamic libraries. Separate baseline and alternate command-line probes
agreed on Swift `#available`, Clang `__builtin_available`, and direct calls
to the two other compiler-rt version-check entry points on macOS 27.2.1.

To repeat the alternate link, copy `lib/builtins/os_version_check.c` and
`LICENSE.TXT` from the pinned Swift LLVM revision into a temporary build
directory. From that directory, check their SHA-256 digests with
`shasum -a 256 -c` and the path to the checked-in
[`LLVM-COMPILER-RT.sha256`](LLVM-COMPILER-RT.sha256) manifest. Compile the C file using
`xcrun --sdk macosx clang -target arm64-apple-macos13.0 -isysroot <sdk> -O2 -c os_version_check.c -o os_version_check.public.o`.
Pass `-Xlinker <absolute-path-to-os_version_check.public.o>` and
`-Xlinker -map -Xlinker <absolute-path-to-link-map>` to the release
`swift build --product MacShellSpike` invocation. Match the index in the
map's live symbol table to the index in its object table and compare
`otool -L` against a stock link from the same toolchain.

The normal release assembly also ran with a temporary Swift wrapper supplying
that object and map. The packaged executable resolved the same live symbol
to the public object with no static archive members in the Swift map. The
bundle had 18 Rust helpers and the exact PairFinder license. The experiment
added the pinned license at `Contents/Resources/LLVM-Compiler-RT/LICENSE.TXT`,
verified its bytes, validated the plist and verified a strict ad hoc signature
on the assembled test app. The local Rust 1.98 install also reported a debug
stripping warning and lacked the two matching compiler-builtins notice files.

A hosted macOS 15.8.3 Apple Silicon run repeated the experiment at `753f74c`
with Xcode 16.4, Swift 6.1.2 and Rust 1.100.1 with matching `rust-src`. The
linked Swift executable again used the public object and listed no static
archive members. The signed test bundle had all 18 default helpers. Byte
comparisons passed for all eight Rust toolchain notices, the locked Cargo
notice file, PairFinder's license and the pinned LLVM notice. The run logged
a SHA-256 inventory of the assembled bundle. Native checks verified a plain
launch, one browser at the exact 100,000-entry folder on cold open, and the
exact browser and comparison destinations on warm opens. The runner removed
the bundle, owned processes and registrations, temporary preferences and the
`rust-src` component installed for this run.
[Hosted bundle and launch receipt](https://github.com/OmniMCP-AI/pairfinder/actions/runs/50875339498/job/157032686521)

#### Public-source runtime release candidate

On Apple Silicon, use a Rust build toolchain with the matching `rust-src`
component and standard-library copyright and license files. Download the
two pinned Swift LLVM inputs to a local directory and pass it to the packager.

```sh
mkdir -p ./target/compiler-rt ./target/macos-candidate
upstream=https://raw.githubusercontent.com/swiftlang/llvm-project/903b9faaae5c43ecc9b7e33f8db9c94c7429374a/compiler-rt
curl -fLSs "$upstream/lib/builtins/os_version_check.c" -o ./target/compiler-rt/os_version_check.c
curl -fLSs "$upstream/LICENSE.TXT" -o ./target/compiler-rt/LICENSE.TXT
bash prototypes/mac-shell/build-app.sh --release-candidate ./target/compiler-rt ./target/macos-candidate
```

At build time, run the packager's Cargo sysroot query from the release source
checkout with the same compiler, Cargo configuration, and flags. Record the
path and keep the sysroot with its notice files available for the ZIP audit.

```sh
rust_sysroot="$(cargo rustc --quiet --locked --offline --profile release \
  --bin pairfinder-list -- --print sysroot)"
printf '%s\n' "$rust_sysroot" > ./target/macos-candidate/rust-sysroot.txt
```

`--release-candidate` selects the optimized build and checks both input
digests against `LLVM-COMPILER-RT.sha256` before compiling the runtime for
macOS 13. The packager publishes
`PairFinder.app` only after the Swift link map assigns the live
`___isPlatformVersionAtLeast` symbol to the public object, shows zero static
archive members, and the build has included all eight Rust toolchain notices.
The verified runtime license is in `Contents/Resources/LLVM-Compiler-RT/LICENSE.TXT`.
Add `--with-drive-create` to include the optional Go helper and its notices.

Use plain `--release` for the stock Swift link and the local Rust notice
warnings described above. Issue 2 tracks review of the release bundle,
its notices, and applicable Apple terms.
[PairFinder distribution terms](https://github.com/OmniMCP-AI/pairfinder/issues/2)

Repeat the release build with `CARGO_NET_OFFLINE=true`. Run `file` over the
app's contents and `vtool -show-build` and `otool -l` on each executable. For
the static inputs, collect a map per executable during packaging using a
temporary Swift wrapper that adds `-Xlinker -map -Xlinker <map>` and a Cargo
linker wrapper that passes `-Wl,-map,<map>` to Clang. Review each map's object
file table.

#### Verify the ZIP for direct distribution

Keep an untouched copy of the app produced by `--release-candidate` as the
pre-signing reference. Sign the helpers in `Contents/Helpers/` before signing
the enclosing app with your Developer ID Application identity. After
notarization, staple the ticket and retain that exact app as the signed
reference. Use Apple's `ditto` to make the ZIP from the retained signed app.
[Apple's bundle signing guidance](https://developer.apple.com/library/archive/technotes/tn2206/_index.html#//apple_ref/doc/uid/DTS40007919-CH1-TNTAG201)
· [Apple's notarization workflow](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow/)

On macOS 14 or later with Python 3.9 or later and Xcode command-line tools,
run the verifier from the source checkout used for the release build. Supply
the ten-character Apple Team ID and the retained Rust build sysroot
independently of the archive.

```sh
ditto -c -k --keepParent "$stapled_app" "$release_zip"
rust_sysroot="$(cat ./target/macos-candidate/rust-sysroot.txt)"
python3 prototypes/mac-shell/verify-release-zip.py \
  "$release_zip" ./target/macos-candidate/PairFinder.app "$APPLE_TEAM_ID" \
  --rust-sysroot "$rust_sysroot" \
  --signed-reference "$stapled_app" > release-audit.txt
```

The verifier extracts a private copy of the ZIP and requires the 18 named
helpers from the default Cargo build, the app executable, and the fixed set of
candidate files for the plist, icon and notices. The verifier compares the
plist and each resource file byte for byte with the pre-signing candidate and
checks executable paths and permissions. It also checks the PairFinder license
and Cargo notices in both apps against the checked-in copies. The verifier
checks the compiler-rt license in both apps against the `LICENSE.TXT` SHA-256
pin in `LLVM-COMPILER-RT.sha256` using local files. It compares all eight Rust
notices in both apps byte for byte with readable, nonempty files in the supplied
sysroot's `share/doc/rust/` and `lib/rustlib/src/rust/library/compiler-builtins/`.
The receipt records these source comparisons. Keep the compiler version and
sysroot path in the release build record to document the toolchain used.

For a candidate built with `--with-drive-create`, use the same Go toolchain on
`PATH` and make the matching build module cache available to Go. Set
`GOMODCACHE` if the build used a non-default cache. The verifier uses the
retained pre-signing Drive executable and the connector source to regenerate
`BUILD-INFO.txt` and all Go module and toolchain notices in a temporary
directory. This check uses only cached inputs.
It requires the candidate to match the full regenerated file list and bytes,
and records that comparison separately in the receipt. The default bundle
requires no Go installation.

After verifying the extracted app's Developer ID signatures, the verifier
applies the same local ad hoc signing settings to private copies of each
executable and then removes the temporary signatures. This gives both copies
the same Apple signing adjustments,
including alignment of the Go helper's linker metadata. Ad hoc signing uses
`codesign --sign -` without a certificate or timestamp. The receipt records
that each pair matched byte for byte after this step.
The app and each bundled helper, including the optional Drive helper, need one
arm64 macOS deployment target at or below the version advertised in the
bundle's plist. This check reads binary metadata. Runtime support requires
testing on the advertised macOS version.

The verifier inventories direct Mach-O dynamic library dependencies of the
extracted app and every bundled helper. It requires canonical absolute install
names under `/System/Library/` or `/usr/lib/` and records the sorted, deduplicated
paths in the receipt. The release file inventory excludes bundled frameworks
and dylibs. Review the link maps for static inputs and test runtime loading
on the advertised macOS version.

With `--signed-reference`, it also checks the exact inventory, permissions,
and bytes of all regular bundle files against the retained stapled app,
including the main executable, helpers and signature files. Both invocations
verify the stapled ticket and macOS distribution policy. On success the
receipt identifies the archive by SHA-256 and records the app version, Team ID
and checks. Attach it to issue 2 alongside the component and license review for
that release.
[PairFinder distribution terms](https://github.com/OmniMCP-AI/pairfinder/issues/2)

With PairFinder installed in Applications, select one or two folders in
Finder and choose **Services → Open in PairFinder**. One folder opens a
browser and two start a comparison in Finder's supplied order. Finder can
filter Services by item type. PairFinder checks the selection count and
folder availability when the command runs.
[Apple’s Services registration guide](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/SysServices/Articles/providing.html)

A single-folder request at startup opens in the initial browser’s left pane
and gives it keyboard focus, including when the pane already shows that folder.
A request received while the app is running opens another browser window. Two folders
open a comparison in the order supplied. macOS receives PairFinder as an alternate folder viewer.
Choose the app explicitly to keep Finder as your usual handler.
[Apple’s handler rank documentation](https://developer.apple.com/documentation/bundleresources/information-property-list/cfbundledocumenttypes/lshandlerrank)

The bundled app handles read-only `pairfinder` links for browsing and comparison.

- `pairfinder://open?folder=/Users/me/My%20Folder` opens one folder in a browser.
- `pairfinder://compare?left=/Users/me/Original&right=/Users/me/Backup` opens a comparison with the named left and right sides.

Use absolute paths to readable folders on local volumes. Percent-encode spaces,
non-ASCII characters and query delimiters within each path. PairFinder rejects
missing, repeated or extra fields, and refuses links to files, packages,
unavailable folders and any other action.
[Apple’s custom URL scheme documentation](https://developer.apple.com/documentation/xcode/defining-a-custom-url-scheme-for-your-app)

The primary browser uses SwiftUI external-event routing on macOS 15 and 26.
On hosted macOS 26.7.3, both the standard and isolated bundles finished a cold
folder launch without displaying a browser when every scene opted out.
Enabling the same routing on a physical Mac running macOS 27.2.1 created two
browsers. The app uses its existing AppKit routing on other macOS versions.
[Hosted launch diagnosis](https://github.com/OmniMCP-AI/pairfinder/actions/runs/50765034935/job/156653546347)

The release build at `b57f9e0` passed plain launches, cold folder opens, and
warm single- and two-folder opens on hosted macOS 26.7.3 (25G342) and on a
physical M4 Mac mini running macOS 27.2.1 (26B131). Plain and cold launches each
opened one accessible, onscreen browser. In the cold browser, the left pane
showed the exact 100,000-entry fixture. A warm single-folder request added one
browser at the requested path. A warm two-folder request preserved both
browsers and added one comparison in the supplied order. The physical check
preserved foreground focus. These checks verified routing and window counts.
The first-scroll timing target remains open.
[Hosted routing check](https://github.com/OmniMCP-AI/pairfinder/actions/runs/50771541729/job/156675200493)
· [First-scroll timing](https://github.com/OmniMCP-AI/pairfinder/issues/10)

On hosted arm64 macOS 15.8.3 (24H241) with Xcode 16.4, the release build at
`8a5ce18` showed one browser on plain launch and zero after a 15-second cold
folder open. The fix at `2609fa0` passed all four Launch Services cases.
Plain and cold opens each showed one accessible, onscreen browser, with the
exact 100,000-entry folder in the cold browser's left pane. A warm single-folder
open added one browser at the requested path. A warm two-folder open kept both
browsers and added one comparison with both requested paths in order. The
passing run verified cleanup of the processes, Launch Services registration,
preferences and fixture files.
[macOS 15 baseline](https://github.com/OmniMCP-AI/pairfinder/actions/runs/50792671816/job/156746582252)
· [macOS 15 verification](https://github.com/OmniMCP-AI/pairfinder/actions/runs/50794041022/job/156751232965)

The fix passed typechecking with the macOS 13 deployment target. Runtime
behavior on macOS 13 and 14 remains unverified.

Earlier packaged tests also exercised Finder Services, Open and Compare links
with the app cold and running, and default-handler preservation. The
cross-version checks above exercised folder opens through Launch Services.
[Desktop integration evidence](https://github.com/OmniMCP-AI/pairfinder/issues/36)

## Browse and organize

The primary browser remembers its window frame and file-pane divider between
launches. Other open browser windows keep independent layouts. AppKit restores
the saved geometry when the primary browser opens again.

Open **PairFinder → Settings** to set the browser's row spacing with **Air**,
**Standard**, **Pro** or **Max**. Standard is the default. Choose **Finder** under
**Keyboard familiarity** to add Command-[ and Command-] for Back and Forward.

Under **File Context Menu**, type “Hide Share from the file menu” or “Show Share
in the file menu”, then choose **Preview** and **Apply**. Use **Undo Last Menu
Change** to restore the previous menu.

Use **+** in either pane to start a tab at its current location with a fresh
history. Select a tab to return to its location and independent Back and Forward
history. Use **×** to close a tab. The curved arrow reopens the last tab or group
closed in that pane. Each pane keeps one tab open and remembers up to ten recent
closures until a workspace is opened or the window closes.

Use the magnifying glass to find tabs by location or group name, including tabs
in collapsed groups. Control-click a tab to pin it or move it into a named group.
Click a group name to collapse or expand it. Its context menu lets you rename,
recolor, ungroup, or close its tabs together. Pinned tabs stay visible when their
group is collapsed and must be unpinned before closing.

The tab groups menu offers to group open tabs with the same parent folder. It
skips pinned tabs and tabs you have moved. Dismissing a location suggestion keeps
it dismissed when you relaunch the app.

Choose **Workspaces**, enter a name, and select **Save Current** to keep the
open tabs, their histories and filename filters, order, groups, pins, active tab
in each pane, and active pane. After relaunch, select the workspace and choose
**Open**. Type in **Filter by name** to narrow the current tab's listing.
Matches update as the listing arrives. Changing the filter or leaving the tab
cancels the previous search.
Workspaces saved before pane tabs open as one tab in each pane. Workspaces are
kept locally under Application Support/PairFinder/Workspaces. If a location is
unavailable, the shell keeps the original path and reports a listing error in
that pane. Use **Retry** when the location becomes available or choose
**Open Home** to browse from your home folder. **Back** returns to the original
path. The other pane and tabs remain usable.

On an Apple M4 Mac mini running macOS 27.2.1, the packaged app restored two tabs
per pane after quitting and relaunching. Each tab kept its location, filename
filter and Back history. Opening the workspace immediately after saving also
returned keyboard focus to the saved pane, where Command-Left navigated Back.
Closing and reopening a tab preserved its filter and history. With a disposable
disk image detached, reopening its tab kept the saved path and showed a listing
error while the other pane continued to navigate. After reattaching the image,
**Retry** restored the filtered listing.

When macOS restores a window, PairFinder restores its open tabs, filters, groups,
pins, active pane, and manual grouping choices.

Each pane's Purpose button opens the current folder's locally stored purpose.
Save explicitly approves the text; Reset removes this folder's override and
Forget removes assignments for this folder and its descendants. Purposes are
stored in Application Support/PairFinder, outside the managed tree. The purpose
adapter can be located with `PAIRFINDER_PURPOSE`. Purpose editing currently
requires a UTF-8 folder path. This prototype does not connect purposes to a model
or grant access to any folder.
Forgetting the tree requires confirmation. If the selected folder contains the
Application Support storage location, the shell rejects the choice before
creating storage; the prototype does not yet offer another storage location.
When the current path is not UTF-8, the path field displays its bytes in
hexadecimal; type a normal path there to navigate to another location.

Choose **Ask PairFinder…** to ask a local question about the active folder. Try
“Find last month’s invoices”, “Find files named report”, “Explain this file”, or
“Organize this folder”. Invoice results use a filename match and modification
dates in the local calendar. Search uses filenames and metadata on the selected
volume, reports partial coverage, and can show the containing folder. Select a
file before asking about its size. Organization opens the Spring Cleaning
review. Set `PAIRFINDER_QUERY` to
use a custom folder-query adapter path.

The packaged app's offline Ask check returned the previous-month invoice and
excluded a current-month invoice and a receipt. It also explained a selected
sparse file using both its logical size and its allocated bytes.

For questions about file contents, switch to **Folder Text**, select **Allow
Folder**, and ask a specific question such as “When is the launch?” PairFinder
indexes UTF-8 Markdown, plain text, embedded PDF text, Word (.docx) and
OpenDocument Text (.odt) body text, and CSV rows in the displayed folder and its
subfolders.
It reuses unchanged text in memory and checks current access and file changes
on each question. Answers quote matching lines. Click a citation to reopen its
surrounding lines. A PDF citation includes the page and the line within its
extracted text. Word and OpenDocument citations give the line in the extracted
body text. If the source changed, ask again for a current citation. The
answer shows possible conflicting values for the same field, unreadable items,
and incomplete coverage. Searches skip hidden entries, links and other volumes,
and cap the files, bytes and depth inspected.

PDF extraction uses macOS PDFKit and reads up to 4 MiB and 64 pages per PDF.
PairFinder retains up to 512 KiB of extracted text per PDF and reports pages
without extractable text, as well as pages omitted due to extraction limits.
To include scans, turn on **Recognize scanned PDF pages on this Mac**. PairFinder
uses Apple Vision locally on up to eight pages without embedded text per
question. OCR citations identify the page and recognized line. Check the source
page when exact wording matters.

Word questions use the main document's body paragraphs, including paragraphs
in tables. PairFinder reads the package locally and reports unsupported or
omitted content, such as headers, footnotes, comments, and embedded objects.
It reads up to 4 MiB per package, 1 MiB of body XML, and retains up to 512 KiB
of extracted text. Word line numbers refer to that extracted text.

OpenDocument questions use body paragraphs, headings, lists, and visible local
sections. PairFinder reports omissions such as tables, headers, footers, and
linked sections. It reads up to 4 MiB per package and 1 MiB each of body and
styles XML. It retains up to 512 KiB of extracted text.

CSV questions use the first nonempty comma-delimited record as column headings.
Citations identify the row and its physical line range, including records that
span several lines. Reopening a citation checks the same file revision and
shows the literal record with nearby lines. PairFinder reads UTF-8 CSV files
up to 512 KiB, with up to 4,000 records and 4,096 bytes per record. It reports
omitted or malformed input and treats formulas as text.

**Remove Access**, switching question modes, or closing the sheet cancels the
local search and clears the grant, its results, and its in-memory index. Open
**Ask PairFinder…** in another folder to grant access there.

**Ask with Ollama…** is an optional route for other phrasings of those tasks. It
requires Ollama in local-only mode at `127.0.0.1:11434` and the name of a model
already installed locally. Each request shows the question before you choose **Send
Question**. The body contains the question as entered, the model name and
generic routing instructions. PairFinder does not automatically send filenames,
paths, folder purpose, excerpts, contents or activity logs. The app uses the
local chat completions endpoint without an API key. Choose a locally installed
model in Ollama. [Ollama local-only configuration](https://docs.ollama.com/faq)
[Ollama’s chat completions API](https://docs.ollama.com/api/openai-chat-completions)

Cancel the prompt to decline the request. **Cancel Search** or closing the
window cancels a running request and discards its result. Each new question
requires its own approval. PairFinder requests a schema for its supported
actions and independently validates the reply. Opening a Spring Cleaning review
still leads to a separate approval before any move. Local browsing and the
**Ask** button remain available when Ollama is unavailable.

On the M4 test Mac, the native model client used a loopback llama.cpp server
with SmolLM2-135M-Instruct Q4_K_M. Both client-handoff prompts selected the
Spring Cleaning preview, and the delete-and-upload prompt was refused. The
model misclassified the last-month invoices example as a filename search.
The offline **Ask** route handles that exact phrase.

A separate run on Apple M4 used Ollama 0.40.25 in local-only mode and
`smollm2:135m-instruct-q4_K_M` with the packaged macOS shell. Declining the
first disclosure sent no request. The next request opened Spring Cleaning
from the client-handoff prompt. The native fixture edited and saved the folder
purpose, refined draft grouping, declined a proposed batch, then approved a
single draft move. The signed agreement, editable master, delivery,
ambiguous scan, and unselected draft retained their original bytes. After
relaunch, Spring Cleaning History restored the moved draft byte for byte.
With the model stopped, a separate run reported the unavailable service and
still allowed local search and pane navigation. A delayed stub also confirmed
that **Cancel Search** discards an answer that arrives after cancellation and
leaves local search available. The model, user profile, and client files used
during the test were disposable. [Ollama release](https://github.com/ollama/ollama/releases/tag/v0.40.25) [Model](https://ollama.com/library/smollm2:135m-instruct-q4_K_M)

With file rows selected and focused, use the application’s **Services** menu
for installed send-only services that accept file URLs or file paths. The
service receives the selected files when you choose its command. Live
handoffs from this menu still need macOS release acceptance.

Select files in one pane and choose **Delegate to Local Harness…** from their
context menu. Choose one compatible native executable, review its path and the
exact JSON, then choose **Approve and Run** for one attempt. **Revoke and
Cancel** stops the attempt and discards its result. The sheet shows cancellation
progress until the attempt stops. The adapter receives relative filenames over
stdin. File contents, credentials and folder paths stay in PairFinder.

The adapter takes one fixed argument, `--pairfinder-request-v1`. For example,
stdin contains `{"files":["original.txt"],"version":1}`. Stdout returns one JSON
object such as `{"rename":{"source":"original.txt","destination":"renamed.txt"}}`
or `{"rename":null}` to decline. PairFinder checks the proposed source against
the original selection and displays both paths for a same-folder rename.
Choose **Approve Rename** to apply that exact change. If the file changed or the
destination is occupied, PairFinder refuses the rename. Use **Recovery → Manual
Change History** to undo a completed rename, including after relaunch.

This prototype uses the macOS `sandbox-exec` utility with a restricted profile,
an empty environment and a ten-second deadline. The utility is deprecated.
If the utility or the adapter fails, the attempt ends and requires a new review.

On macOS 27.2.1 (26B131), the packaged app at `e23b34a` showed the exact
filename-only JSON before approval for the bundled `HarnessFixture`. Closing
the review left the helper idle. In a separate run, **Revoke and Cancel** showed
cancellation progress while the delayed helper was alive. The final
cancellation message appeared after the helper exited, with the proposal
controls absent and the fixture file and history preserved. The valid
fixture displayed both paths and applied the rename after **Approve Rename**.
**Recovery → Manual Change History → Undo** restored the original filename
and contents.

Choose **Document Revisions…** to review likely drafts, PDF exports and signed
copies in the active local folder. PairFinder checks filenames and metadata for
up to 1,000 immediate entries, using PDF, DOCX, RTF, Markdown and plain-text files.
Expand a group to see the suggested order and which filename markers contributed.
Similar names can belong to unrelated documents. If a signed copy is authoritative,
keep it alongside the editable source.

Choose **Compare Word and PDF Text** to check up to 48 accessible DOCX files
and embedded text from up to 24 PDFs in that folder. PairFinder uses shared
phrases to suggest likely DOCX-to-DOCX and DOCX-to-PDF pairs with different
filenames and flag weak matches among similarly named files. The report shows
overlap and coverage. PDF text extraction requires accessible embedded text
throughout the document. Version order and signed-copy status remain inferred.

Choose **Preview with Previous…** to see two originals side by side in Quick Look.
Choose **Preview These Files…** to see the originals from a specific Word and PDF pair.
**Text Diff with Previous…** shows line changes for supported text files.
When both adjacent candidates are DOCX, **Word Body Text Diff with Previous…**
compares lines extracted from their main document bodies, including table
paragraphs. It rechecks the exact originals from the revision review and reports
omissions such as headers, notes, comments and embedded objects. The review
leaves files in place.
Set `PAIRFINDER_REVISIONS` to use a custom revision review adapter path.

Choose **File → Organize a Folder…** and pick an existing local folder, or choose
**Spring Cleaning → Review Folder…** to review the active folder. Both open a read-only preview.
It checks filenames and metadata for up to 1,000 entries and six levels on the
selected local volume. Set exclusions as relative paths, one per line, then
choose **Review Folder**. Links, other volumes, excluded and unreadable entries,
and scan limits remain visible in the review. Choose **Preview** or press Space
from either list to see the selected entry's metadata and explanation alongside
an in-app Quick Look preview of the eligible original. Spring Cleaning checks the
original against the scan before previewing. Review the folder again if the
original or its location changed. Unchecked items and archives have metadata
only. Quick Look renders supported files through macOS using the live path.

The preview uses a saved or inherited purpose when available. Filenames for
signed records and editable files can suggest a client-handoff purpose.
**Review and Remember…** opens the purpose editor for explicit approval.
In **Folder Memory…**, choose **Review Instruction File…** and select a UTF-8
text file directly inside the folder. The supported file contains one line,
`Keep recognized drafts in place.`, and fits within 4 KB. Check the source and
rule, then choose **Trust Instruction** to protect drafts in this folder and
its descendants. Folder Memory shows the saved rule and source path. Later
reviews use the saved rule even if the source file changes. Choose **Forget
Principle** at the folder where you saved it to remove it. Folder instructions
have no effect on access or approval requirements.

In a packaged macOS check at `d5defd7d289a1901ab78806ed9303d732d8ea7aa`,
the native picker showed the exact source path and rule. Canceling the review
left the draft move proposed. After explicit trust, editing the source file
and relaunching, the child folder showed the inherited rule and kept its draft
in place. The sibling still proposed moving its draft. Other proposed moves
still required file approval. Forgetting the principle in the parent restored
the child's draft move proposal. The previews and canceled approvals left the
fixture files in place.

Browse the original and proposed trees independently. The review keeps signed
and editable versions, marks draft archive candidates and leaves ambiguous
files in place. Select a proposed file and use **Keep selected file in place**
to remove its move from the simulation. Content shown in Quick Look stays
separate from purpose inference.

Choose **Refine** for offline requests such as “Leave scan-017.pdf where it is”
or “Move Acme draft 2.docx to Acme/Drafts/”. Use the exact original filename or
relative path. End destination folders with a slash, and quote a filename that
contains “ to ”. A move changes an existing proposal and keeps the original
filename. Check the exact paths and choose **Update Preview** to accept the edit.
When a file already has an edit or exclusion, the request shows the current
choice. Change it in the proposed tree if needed. Named edits and exclusions
survive “Keep drafts under each customer”, “Group drafts together” and later
Ollama grouping refinements.

Use **Refine with Ollama…** to request either draft grouping in your own words.
Review the text and confirm local-only mode before sending it to Ollama at
`127.0.0.1:11434`. PairFinder sends the displayed text and classification
instructions. Check the suggested grouping and choose **Use Grouping in Preview**
to update the draft while keeping edits and exclusions. **Review Changes…**
still opens the file approval flow.

A headless check used the same Swift model client against llama.cpp 1.2.0 on
loopback with Qwen2.5-0.5B-Instruct Q4_K_M. It recognized both grouping choices
and rejected a deletion-only prompt. It misclassified a mixed grouping-and-apply
request and a custom destination, so the app displays the interpreted grouping
before changing the preview. This check used synthetic prompts and did not
launch the app or Ollama.

After the same grouping correction in two reviews of a folder, Spring Cleaning
offers to remember it. **Remember** uses the choice as the default in future
reviews of the folder and its subfolders. The closest saved folder takes
precedence. **Dismiss** hides that offer in future sessions. Open **Draft
Grouping Preferences…** to see, edit or forget local choices, or turn off
offers. Remembered grouping only affects proposals. Applying moves still
requires approval.

Choose **Review Changes…** to check the exact sources, destinations and planned
folders. For eligible draft files, **Add “Review”** adds an uncolored Finder
tag. A tag starts unchecked and keeps its file in place for this batch. Approve
up to 100 changes at a time. Changes to the review require fresh approval, and
the apply window expires after five minutes. PairFinder skips changed items,
protected paths and occupied destinations. A batch can create a folder when
the recovery journal and destination are on the same volume.

Edit the **Proposed** tree while the original stays visible. Drag a proposed
file onto a folder in the right pane, or select the file and choose
**Edit Destination…** to enter a relative folder and filename with the keyboard.
Use **Propose Folder…** to add one folder or a nested path. Select it under
**Proposed folders** in the review to create it even when no files will move
there. **Validate Selected Changes** lists all new folders, including missing
parents, before **Apply Reviewed Changes**. An approved move also creates its
required missing folders. **Keep selected file in place** excludes the file's
proposed changes. **Undo Edit** reverses the last draft edit without touching disk.

Later refinements keep your current edits and exclusions and show differing
suggestions. Use **Use Suggestion** to discard the manual edit for an item.
Conflicting destinations or stale originals stay visible and affected operations
stay out of approval. If the reviewed root is replaced, reset or undo the old
draft before approving changes. **Review Changes…** and **Review Destinations**
show the exact selected paths and required folders. Applying creates one history
entry that supports Undo for completed moves and created folders. Undo leaves a
created folder in place if its contents or identity changed afterward.

Open **Spring Cleaning → History…** to inspect completed, skipped, interrupted
and unattempted steps. **Undo Completed Steps…** reverses the completed work
after restart where recorded file and folder state still matches. Later edits
and interrupted steps with uncertain outcomes stay in place for inspection.
If the original name is occupied, choose **Restore with a Different Name…**
on the blocked step. Review the exact alternate path in the original folder.
PairFinder rechecks the moved file and keeps the occupying item. History
records where the file was restored.
Undo of a Review tag keeps other tags added later and keeps the Review tag if
you changed its color. Set `PAIRFINDER_CLEANING` to use a custom review adapter path.

The packaged macOS app was interrupted after native approval of 91 moves in a
disposable fixture. After relaunch, History showed four completed steps (one
folder and three moves), one interrupted move, and 87 unattempted moves.
**Undo Completed Steps…** restored two originals byte for byte and preserved a
later edit at the third file's moved path, along with its containing folder.
The interrupted move stayed at its source and remained marked for inspection.
The unattempted files and a deselected signed record stayed in place.

Choose **Export Skill…** during a review or after the approved changes complete
successfully. The skill uses the draft grouping from that review.
In **Spring Cleaning Preferences…**, turn on **Suggest saving recurring
reviews as skills** to get an inline **Save as Skill…** offer after the same
grouping correction in two reviews of a folder. The workflow offer and the
local grouping offer can be dismissed independently. **Reset Suggestions**
clears correction history and dismissals and keeps remembered groupings.
Enter a shareable name such as `customer-draft-review` for the folder containing
`SKILL.md`. The export includes the name, draft grouping, generic workflow,
tool requirement and sample input. Folder paths, exclusions, per-file
corrections and saved purposes stay local. Existing exports remain intact.

To replay the skill, navigate to another folder and choose **Spring Cleaning →
Open Skill…**. Open a `SKILL.md` from PairFinder and check the shown folder
and grouping. Choose **Review Folder** to approve a fresh, read-only preview.
The imported review uses the currently selected folder's filenames and
metadata to infer purpose, with no saved-purpose lookup. PairFinder accepts its
own version 1 definitions and uses the built-in review adapter for playback.

To add a portable skill to the menu, choose **Spring Cleaning → Add Skill to
Menu…** and open its `SKILL.md`. Try it on the generated sample, then choose
**Enable Menu Item**. Exporting creates the shareable definition on disk.
Enabling saves a local copy for the menu.

Open a third-party `SKILL.md` from the same menu to inspect its declarations and
source text. PairFinder displays declared origin, revision, license, tools,
dependencies and effects when it finds them in simple frontmatter. Host metadata
and the full document are available as text. It also looks for adjacent
`LICENSE`, `LICENSE.txt`, `LICENSE.md` and `COPYING` files. Each inspected file
must be a regular UTF-8 file on a local volume and at most 64 KB. Declarations
and licenses are unverified.

Use **Try Sample** to preview the original and proposed paths for two disposable
files generated by PairFinder. **Enable Menu Item** becomes available after the
sample succeeds. Run the skill from **Spring Cleaning → Reviewed Skills** and
choose **Review Folder** to approve that folder for a metadata-only preview.

On macOS 27.2.1, the packaged app at `2c205c7` opened a synthetic handoff
through **File → Organize a Folder…**. The offline refinement “Keep drafts
under each customer” changed the grouping. The approval listed
`Nova/Drafts/Nova draft.docx` and `Nova/Nova signed.pdf` as destinations.
Applying created the two folders, moved both files byte for byte, and left the
excluded folder untouched. The completed review exported
`customer-draft-review/SKILL.md`. The file matched the checked-in portable
fixture exactly, with the chosen name, grouping, generic steps, tool and
sample inputs. It contained no fixture paths, credentials, approvals or
folder memory.

A new app session with separate local storage opened just that `SKILL.md`
while browsing a fresh folder. The trees appeared only after **Review Folder**.
The proposed tree showed `Orchid/Drafts/Orchid draft.docx` and
`Orchid/Orchid signed.pdf`. Both originals stayed in place byte for byte.
**Try Sample** enabled the named menu item. Running it from the menu asked
for fresh folder approval, and **Remove from Library** removed the item while
preserving the shared definition.

Compatible definitions use simple single-line frontmatter. Here is an example
of a third-party skill that uses the built-in reviewer.

```yaml
---
name: customer-handoff
description: Preview a customer handoff folder.
source: https://example.org/customer-handoff
revision: r1
license: MIT
required-tools: pairfinder-cleaning
capabilities: folder-metadata
effects: preview-only
pairfinder-format: "1"
pairfinder-workflow: spring-cleaning
pairfinder-grouping: customer
---
```

The grouping may be `customer` or `together`. The Markdown body is available as
source text. Definitions that request other tools, dependencies, host features,
or capabilities stay available for inspection.

Choose **Manage [skill] → Reload Skill…** to inspect a changed source file,
then try the sample and enable the update while PairFinder is running. The
saved revision stays available through a failed reload. Use **Restore Previous
Revision** to reopen the last saved definition even if the source file is
missing. **Disable Menu Item** hides the run action and keeps the saved revision.
**Remove from Library** removes the saved menu item and its revision history.
The original `SKILL.md` stays on disk.

Right-click a row to open it, choose a compatible macOS application for a file,
reveal the item in Finder, or open the system share menu. The app chooser
queries Launch Services and leaves the system default unchanged.

Choose **Inspect Video Details…** from an MP4, M4V or MOV row. The sheet shows
the chosen executable and why it was selected. Expand **Command Details** to
see the exact arguments. Choose **Inspect** to read duration and resolution from
the local clip. PairFinder searches `PATH`
and standard package-manager paths for `ffprobe`. The macOS Spotlight command
`mdls` can supply those properties for indexed files. Choose a preferred tool
or **Unix tools only** to exclude Spotlight. If an explicit preference cannot
be used, select an available alternative in the sheet. Inspection requires a
downloaded file on a local volume and times out after five seconds.
**Offline only** is on by default. When ffprobe is unavailable, turn it off to
show **Get ffprobe…**. If Homebrew is installed in a standard location, review
the command and choose **Install in Terminal**. Homebrew shows its progress and
may download or update packages. Return to PairFinder to check whether ffprobe
is available. You can instead confirm **Open FFmpeg Website** to install it
another way. [Homebrew's FFmpeg package](https://formulae.brew.sh/formula/ffmpeg)

Use **Teach Interface…** to add a status field for the total duration of selected
videos. Select a mix of files in the active pane, then describe the field or paste
a reference excerpt, such as “Show the total duration of selected videos.” Choose
**Generate Preview** to see which tool PairFinder will use, each sample's result,
and any unsupported files or missing tool capabilities. **Export Request…** saves
the request as a plain-text file for sharing, including requests for other features.

Use **Generate with Ollama…** for a description or reference the built-in matcher
doesn't recognize. After you confirm local-only mode, PairFinder sends your text
and the supported-field instructions to the local Ollama endpoint. The preview
checks selected rows on your Mac. It requires a separate **Enable Field** or
**Save Edit** action to change your status fields.

Choose **Enable Field** to show the readout beneath the panes. It updates with the
active selection and checks up to 20 rows in pane order. The readout distinguishes
measured, unsupported, unavailable, and unchecked files. It uses the same local
MP4, M4V, and MOV support, tool preferences, and five-second per-file timeout as
**Inspect Video Details…**. Changing the selection cancels its in-progress reading.
Reopen **Teach Interface…** to preview and save a different display name, roll back
the last name edit, disable or re-enable the field, or remove it. These actions
preserve the browser's existing preferences and access grants.

For another field, try “Show the total size of selected files.” The size readout
adds the logical sizes of selected regular files. It skips folders and links and
reports unavailable items. For a count of regular files, try “How many files are
selected?” The count skips the same items and reports unavailable rows. The size
and count previews check up to 20 rows. Once enabled, their readouts check the full
selection. Each status field can be enabled and managed independently.

Choose **Export Preview…** to share a field with your edited display name before
enabling it. Use **Export Field…** to share a saved status field. In another
PairFinder installation, select sample files and choose **Import Field…** in
**Teach Interface…**. Review the imported field with those samples, then choose
**Enable Field** or **Save Edit**. The JSON definition contains only the
supported field type and its name. A video field uses the video inspection
preferences of the installation where it runs.

Choose **Browse ZIP Contents…** from a ZIP file's row menu to see member
paths, sizes and modification times. Select a member and choose **Preview Text**
to read an unencrypted UTF-8 text file up to 128 KiB using stored or Deflate
compression. **Export Member…** reviews a destination folder and filename for
one unencrypted regular member up to 16 MiB. PairFinder checks the archive
revision, member integrity and destination folder before creating the file
without replacing an existing entry. Reopen the browser if the archive changes.
**Manual Change History** can move an unchanged export to same-volume Recovery.
Set `PAIRFINDER_ZIP` to use a custom adapter path.

Choose **Finder Tags…** from a row's menu to see tag names and colors on that
item or the selected files and folders. Enter a tag name, choose **Add**,
**Remove**, or **Change Color**, then choose **Apply**. **Reveal in Finder**
opens the selection there, and **Refresh** rereads tags after a Finder edit.
**Undo Last Tag Edit** reverses the latest tag edit from this window during the
current session. It preserves later changes to other tags and reports conflicts
if the edited tag or item changed. If another file takes the selected item's
place while the editor is open, reopen **Finder Tags…** from the replacement's
row to edit it. The editor supports modern Finder tags.

In a packaged macOS fixture run, Finder’s **Get Info** displayed the original
tag and the red tag added in PairFinder. After an independent green tag was
written to the file’s Finder metadata, **Refresh** showed it and **Undo Last
Tag Edit** removed only the red tag. The original blue tag, the green tag, and
a separate extended attribute survived. Applying again with the file locked
reported a write error and left the metadata intact.

Open **Tag Collections…** in the toolbar to save a name, Finder tag, optional
color and filename filter. Choose the folders to search, then save. **Refresh**
reads current tags and lists matching original file paths. Each folder reports
its own matches, unavailable volume or revoked access. **Revoke Access** and
**Clear Collection Access** keep the rule and saved folder paths. To restore
access, select the saved folder again. A replacement directory at the same path
requires approval.

Collection rules and folder approvals are stored in Application Support/
PairFinder/Tag Collections. Results are held in memory. Scans check regular files
and skip symbolic links and nested volumes. Each selected folder has a limit of
20,000 entries, 500 matches and 32 levels of subfolders. Partial results are
marked in the collection window.

In the toolbar’s **New** menu, choose **New File** or **New Folder** for one item,
or **New Files…** or **New Folders…** to enter one name per row in the active pane.
From a row, choose **Rename**, **Copy to Other Pane**, or **Move to Other Pane**.
Select multiple regular files or folders to edit their names with **Rename Items**.
Leave a name alone to omit that item from the batch. You can also select multiple rows to
copy or move them to the other pane. Choose **Skip** or **Keep Both** for collisions.
Single-file **Skip** and **Keep Both** copies check the source and destination
folder identities from the review. This includes the volume UUID when macOS
provides one. When a reviewed path has been replaced, open a new copy review.
In-place changes to the file before confirmation remain eligible.
Moves and renames check the reviewed item's identity before submitting the change.
If the item has disappeared or been replaced, that step reports the change and
leaves the current occupant in place.
Use separate operations when a rename needs the original name of another item
in the batch.
The app runs the batch in order and lists each result, including failures.
**Cancel Batch** requests cancellation of the active file or folder copy before
it is published, including while it waits for Manual Change History, and leaves
later items unprocessed. An unresponsive drive or
share can delay cancellation. Copies that have begun publishing report their
actual result. **Stop After Current** lets the active operation finish. Recorded
batches stay grouped after restart in **Recovery → Manual Change History**. Review the listed
changes and use **Undo** on an item or **Undo Batch…** to undo completed changes
in reverse order. You can stop batch undo after the current change and inspect
each result there. To undo a creation or copy, first choose a private
Recovery folder on the same volume as the item to undo. Undo moves the unchanged
item into Recovery, where it can be restored. Undoing a copy leaves its source
in place. Undoing a move or rename requires the original name to be free.
An unchanged moved folder carries its current contents when it is restored.
History keeps any interrupted
operation and its paths for inspection. Keep the affected entries and their
parents stable during the operation, including Undo. Recorded copies, moves,
and renames require a filesystem with exclusive rename.
For a single regular-file copy, choose a private same-volume folder in
**Recovery**, then select **Replace with Recovery** in the copy sheet. Review
the source, destination and Recovery folder before choosing **Replace File**.
PairFinder moves the original into Recovery before it publishes the copy.
Undo in **Manual Change History** uses that Recovery folder after restart. It
puts an unchanged replacement into Recovery and restores the original. After
an interruption, use the Recovery folder and record IDs in history to find the
saved versions. Restore to an alternate path if the destination is occupied.
Recovery is on the same volume, so an independent backup still protects
against volume loss.

Use **Cancel Copy** during a single ordinary file copy to request a stop
before publication. A stalled filesystem can delay cancellation while its
current I/O returns. If the file is already being published, PairFinder reports
the outcome and retains Undo when it was enabled. The native cancellation
fixture queued a stop before the helper began, left the original unchanged,
and created no destination.

On macOS 27.2.1 (26B131), the packaged app at `484795931505cc85880667233792dca5a415ec84`
created one folder with **New Folder…** and two more with **New Folders…**.
The batch result listed both creations and a skipped name collision, and the
pane refreshed with the three new folders. The occupied folder kept its contents.
After quitting and relaunching, **Manual Change History** showed the standalone
creation and a batch with two recorded steps. **Undo Batch…** and **Undo** moved
the three unchanged folders to the selected same-volume Recovery folder.

In the same packaged app, **Copy 2 Items to Other Pane…** showed item 1 of 2 for
3.08 seconds while a separate process held the fixture history directory's
exclusive lock. **Cancel Batch** reported the first file as cancelled and the
second as unprocessed within 0.36 seconds, with the lock still held. The sources,
destination and journal kept their bytes and metadata. Retrying after release
copied both files byte for byte, refreshed the panes and recorded both changes.

Set `PAIRFINDER_FILEOPS` to use a custom adapter path.

Use Command-C in a file pane or **Copy** from the row menu to put native file URLs
on the clipboard. Shift-click or Command-click to select several rows for copying.
Drag a row out of the pane to provide its file URL to the receiving app.

Use Command-V or **Paste Files** with the receiving pane active to copy files or
folders. **Copy to Other Pane…** in the row menu opens the transfer review for a
folder or multi-item selection. Dropping files or multiple items opens the same
review sheet.
Choose **Skip** or **Keep both** for conflicts, then **Copy** to start or **Cancel**
to close the review. Use **Stop After Current** to leave the rest of a running
batch untouched. An unmodified drop with a single folder opens it in the
receiving pane. Hold Option to review a copy, including for a single folder.
Hold Command between PairFinder panes to review a move. The move checks that
the source is still the item dropped and records successful moves for Undo.
Transfers to and from other apps use copy.
Incoming transfers enable **Record undo** by default. Turn it off to copy without
adding items to Manual Change History. A folder copy preserves nested symlinks as
links. A folder that contains a mounted volume or a special file fails as a single
item. Folder copies preserve directory names and contents. Directory ACLs,
extended attributes and timestamps are omitted.

On macOS 27.2.1, Finder pasted two files copied together from PairFinder and
the originals stayed in place. A file copied from Finder opened the native
PairFinder transfer review. Both Cancel and Skip left the source and occupied
destination byte-for-byte unchanged. The test restored the clipboard after use.

A separate macOS 27.2.1 fixture used a floating PairFinder test window next to
a dedicated Finder window. Option-drag from Finder opened Copy review. Cancel
left the original in place and the destination empty. Approving a repeat drop
copied the original bytes. A plain folder drop navigated to the original folder.
An outbound Option-drag copied a file into a Finder folder, and a separate
native attachment app received the exact bytes of a dragged file. Both outbound
sources stayed in place.

Choose **Compare** in the window toolbar to compare the two open folders. The
sheet shows metadata differences and any unavailable paths. Enable **Include
subfolders** to recurse, and enter a timestamp tolerance in seconds if needed.
Choose **Verify file contents** in trusted local folders to check matching regular
files byte by byte. Add relative paths under **Exclusions** to leave them out of
the scan. Verification uses a live filesystem view and rejects detected
changes. Closing or cancelling the sheet cancels its comparison worker.

Choose a copy direction and select eligible regular files, then choose
**Review Copies…** to check their full destinations. The receiving parent
folder must already exist. Each approved copy rechecks the reviewed file and
folders and publishes only to an empty destination. Compare shows occupied
destinations, and **Copy Results** shows which files were copied, cancelled,
or skipped. Choose **Cancel** to close the review before copying. Use **Stop
Copying** during the batch to request cancellation before publication and
skip the rest. PairFinder shows **Stopping copies…** until the helper reports
the active file's outcome. Use **Undo…** on an unchanged copy to move it into
an owner-only Recovery folder on the receiving volume.

On macOS 27.2.1 (26B131), the packaged app at `43cb77a` showed the full paths
for three left-to-right copies and flagged an occupied destination. Cancelling
the review created no copies. In a second approval, the fixture briefly paused
the bundled helper after it staged 8 MiB of the second file. The native **Stop
Copying** button showed **Stopping copies…** before the fixture resumed the
helper. **Copy Results** showed one completed copy, one cancelled copy, and
one skipped copy. The staging folder was removed, the cancelled and skipped
destinations stayed empty, and the sources and occupied destination retained
their original bytes. **Undo…** moved the completed copy into the disposable
Recovery folder, where its bytes matched the source.

For an eligible occupied counterpart, choose **Review Replacement…** on that
row and select a private Recovery folder on the destination's volume. Review
the exact paths before choosing **Replace File**. PairFinder preserves the
existing file in Recovery, rechecks comparison evidence before publishing,
and records the outcome in **Manual Change History**. Undo restores the
original while preserving the replacement in Recovery. It refuses to overwrite
an intervening edit. The packaged Mac app verified one replacement and its Undo.

**Save Pair** stores the original local folders, their volume and directory
identities, the direction, exclusions and comparison options. Open an entry under
**Saved Pairs** to manually recheck those locations and see which files are
eligible in the saved direction. Each run requires fresh selection and approval.
Pairs saved by earlier builds need **Authorize Pair** once to capture the folder
identities. If either folder is unavailable or replaced, the run stops. Open the
original folders and save the pair again to change its settings or locations.
**Copy Results** marks interrupted attempts for inspection. A stopped helper can
leave a private `.pairfinder-copy-…` staging folder beside its reviewed destination.

On macOS 27.2.1 (26B131), the production `pairfinder-compare` helper at
`0d7c69a` completed the first reviewed copy in a saved pair. The fixture paused
the second copy after staging 7 MiB of a 512 MiB file, before the final rename,
then force-unmounted and detached the disposable APFS image. On resuming, the
helper reported that the saved destination folder was unavailable and stopped.
After remounting the same volume, the second destination was absent and the
sources and an occupied destination were byte-for-byte unchanged. The partial
stage was still present with owner-only permissions. The fixture inspected and
removed it. Manual Change History held one Undo, which moved the first copy into
Recovery with matching bytes.

Set `PAIRFINDER_COMPARE` to use a custom adapter path.

Right-click a single local UTF-8 `.txt` file up to 2 MiB and choose
**Convert Text to RTF…** or **Convert Text to HTML…**. Choose an output folder,
name and font size, then click **Preview** to review the converted sample, the
destination and the literal `textutil` arguments for the saved copy. The HTML
preview shows the markup as text.

For a single local file up to 16 MiB, choose **Compress to Gzip…**. Set the
output folder and `.gz` filename, and choose a compression level from 1 to 9.
**Preview** runs the compressor to measure the result and shows both sizes and
the literal `gzip` arguments. PairFinder leaves the source name and timestamp out
of the Gzip header.

For a local `.gz` file up to 16 MiB, choose **Extract Gzip…** and set the output
folder and filename. The preview shows the compressed size, actual extracted
size and literal `gzip` arguments. The 32 MiB extraction limit applies to all
Gzip members combined. A `.tar.gz` file extracts to a single `.tar` file.

For a local XML or binary `.plist` up to 2 MiB, choose **Convert Property List
to JSON…**. Review the JSON sample, measured size and literal `plutil` arguments
before saving. Property list dates and other values without a JSON representation
cause the conversion to fail. [macOS `plutil` manual](https://keith.github.io/xcode-man-pages/plutil.1.html)

Changes to the conversion settings require a new preview. Approval runs Apple's
`/usr/bin/textutil`, `/usr/bin/gzip` or `/usr/bin/plutil` on a private staged copy and publishes to
an unoccupied path. The original stays in place. The utility can read the staged
input and macOS libraries and fonts, and it writes to PairFinder's inherited
output descriptor. The macOS sandbox denies direct network access and
path-based writes. This prototype uses macOS's deprecated `sandbox-exec` and
reports a failure if confinement is unavailable.

**Stop Conversion** terminates and reaps the utility before removing its staging
files. A forced kill of the helper itself can leave a private
`.pairfinder-convert-…` directory beside the destination. **Undo…** in the result
sheet moves an unchanged output into an owner-only Recovery folder on the same
volume. The sheet holds the conversion receipt until it closes. Build
`pairfinder-convert` and `pairfinder-compare` with Cargo before using these actions.

Choose **Disk Usage** to scan the active pane's folder in a separate window.
PairFinder shows regular-file sizes as allocated blocks and logical bytes.
The treemap scales rectangles by the selected size, with **List** available
for all entries, including folders with zero bytes. Click a folder to scan it
within the original root. **Back** restores the previous results, and **Stop**
keeps the subtotal already received. Coverage gaps show sample paths and count
skipped entries, including directories on another volume. The scan skips
symlinks, counts each hard-linked file at its first observed path, and reads
metadata without opening file contents. Each drill starts its own hard-link
accounting. Allocated bytes can differ from actual free space reclaimed on
filesystems with shared blocks.

Choose **Scan & Remember** to save the latest complete scan of the folder you
opened in Disk Usage. Later complete scans of that same local folder show how
allocated and logical totals changed since the saved scan. Expand **Child
Folder Changes** to see changes to its immediate subfolders, including bytes
in their descendants. PairFinder compares a subfolder only when the raw name
and directory identity match in two complete scans on the same local volume.
New, missing and replaced folders have no byte delta. PairFinder also skips
subfolder deltas when either scan found hard-linked files in that subfolder,
since scan order can move the counted bytes between paths.

Capture a new baseline to use child folder comparison with older remembered
scans. Subfolder measurements require a stable scan root and are stored for
roots with up to 128 immediate subfolders. No child folder comparison appears
with an incomplete scan, including denied paths or a volume boundary. To
compare a deeper level, open Disk Usage from that folder and remember a scan.
PairFinder stores the scan date, identities, totals and measured child folder
names on this Mac. **Scan & Remember** updates the baseline and **Clear Scan
History** removes it.

On macOS 27.2.1 (26B131), the packaged app rendered three proportional treemap
tiles using the bundled disk usage worker directly. Activating a folder tile
opened its own treemap, and **Back** restored the parent's tiles and totals. A
denied child produced a permission gap and a partial subtotal of 65,536 readable
bytes. **Scan & Remember** declined that baseline.
In a separate run, a test wrapper paced the original bundled worker events from
120,000 local fixture files. Disk Usage showed increasing partial subtotals,
then 2.5 MB complete for 120,602 entries. The browser navigated to its parent
folder while Disk Usage still showed a partial subtotal.

If a complete comparison shows more allocated space, **Review Folder Growth…**
opens a Spring Cleaning preview for that folder. Free Space suggests an
available, remembered review folder on the selected volume. **Review…** opens
the folder chooser there for explicit confirmation. A dismissed or unavailable
suggestion leaves the general **Review a Folder…** action available.

Using the bundled workers directly, **Scan & Remember** recorded a baseline.
After a 4,096-byte fixture edit, **Child Folder Changes** attributed the allocated
and logical increases to the matching child. **Review Folder Growth…** carried
the measurement for the same folder into **Cleanup Advice**. Clearing scan
history from another window removed the measurement when advice was reopened.
A standard Free Space review of the same folder opened advice without a growth
measurement. The scans and reviews preserved the fixture paths, modification
times and file contents. An earlier packaged-app check showed status without a
byte delta for missing and replaced folders.

Free Space discovers local volumes from the macOS cached mount table. It
filters out network mounts before requesting volume metadata, so passive
monitoring can run while a share is slow or waiting for permission.

The packaged Mac app showed one reserve notice while browsing. **Review Free
Space** opened the affected volume with its live reading. Selecting a test
folder opened the read-only Spring Cleaning preview and, with opt-in enabled,
the folder appeared as a suggestion. Dismissal persisted after relaunch.
Snoozing hid the browser notice. The fixture files stayed unchanged.

Set `PAIRFINDER_DISK_USAGE` to use a custom adapter path. The adapter reads
one tree per request and streams results.

In a file pane, choose **Send To → Manage Destinations…** to save a local
folder or an SSH folder. SSH destinations use an OpenSSH host alias, a remote
account and an absolute remote folder. Choose a saved destination from a
selection’s **Send To** menu. Local destinations accept files and folders through
the standard transfer review. For SSH, select files, connect, then review and
confirm each file. PairFinder uses the configured trusted host and stages each
upload before it publishes the file.
It skips conflicts and follows the remote filesystem’s access and capacity
limits. Canceling the connection stops the current upload and leaves source
files in place.

A packaged macOS 27.2.1 (26B131) fixture saved an SSH folder through
**Manage Destinations…** and selected it from a file’s **Send To** menu.
The review showed the direction, account, host alias and exact paths. Against
loopback OpenSSH, approval copied identical bytes and preserved the source.
An occupied name was skipped and a read-only directory refused staging. The
destination remained in the menu after relaunch, and trying it with the server
stopped produced a connection error. The fixture used a temporary OpenSSH
configuration and strict host checking.

The terminal button in a file pane opens macOS Terminal at that pane’s folder.
A mounted SMB folder opens in a local shell on this Mac. For an external
folder-open request, use `open -a /path/to/PairFinder.app /path/to/folder` or
pass two folders to compare. PairFinder accepts local folder URLs through the
macOS open event.

Choose **File → Browse SSH…** or **SSH…** in the toolbar. Enter an existing
OpenSSH host alias and choose **Connect**.
The browser starts in the remote login directory. Select a folder to open it, or
use **Up** and **Refresh**. OpenSSH uses the configured account, identity, agent
and known-hosts files. The host key must already be trusted and authentication
must work without a prompt.

Choose **Open Remote Terminal…** in the SSH browser or a connected Send To
SSH folder. Review the OpenSSH account, host alias and current remote folder,
then choose **Open Terminal**. PairFinder asks macOS to open a temporary,
single-use command file in Terminal. Terminal opens a separate interactive SSH
session and shows connection errors if the host goes offline or the folder is
unavailable. The remote folder must have a UTF-8 path without control characters,
and the remote account must allow a shell session.

The packaged fixture displayed the saved account, host alias and exact current
folder in the remote Terminal confirmation. A follow-up on macOS 27.2.1 ran
the generated command against isolated loopback OpenSSH with a temporary
client configuration and a pinned host key. The requested account opened an
interactive shell in the exact folder, including spaces, quotes and Unicode,
and returned the shell's exit status. A missing folder, a mismatched host key
and a stopped server each failed before an interactive shell opened. The local
handoff preserved the exact fixture folder URL.

On GitHub-hosted macOS 26, pressing the Left pane’s terminal button once opened
a new Apple Terminal shell. Two working-directory samples matched the exact
Left pane folder, including spaces, an apostrophe and Unicode. Teardown stopped
the owned processes and removed the fixture. [Hosted local Terminal check](https://github.com/OmniMCP-AI/pairfinder/actions/runs/50803348330/job/156782789073)

The earlier AppleScript handoff required Automation consent.
The packaged command-file handoff passed on hosted macOS 15.8.3 at `5404f7c`.
Cancel opened neither Terminal nor an SSH session. Approval opened an
interactive OpenSSH session in the exact fixture folder, which contained
Unicode and quotation marks. With the server stopped, Apple Terminal showed
`Connection refused`. The check used strict host-key verification and confirmed
cleanup of the temporary SSH configuration and owned processes.
[Hosted remote Terminal check](https://github.com/OmniMCP-AI/pairfinder/actions/runs/50865472889/job/156998235403)

Choose **Download…** beside a regular file, pick a local folder and review the
remote path and local destination before choosing **Download**. The picker starts
in the active local pane. The review shows the resolved destination and holds a
handle to that folder for the current SSH session. If the selected path moves or
points to a different folder, choose the destination again. Selecting **Back**
discards the review. PairFinder stages the file on the destination volume
and skips any existing item at the destination, including one that appears
during the copy. Publication requires a filesystem that supports hard links.
**Cancel Download** ends the SSH connection. Cancellation and disconnect before
publication discard the stage and preserve the source. For an ordinary local
folder, an abrupt process kill can leave a hidden owner-only
`.pairfinder-download-*` staging directory. Keep the selected folder and its
ancestors under your control during the download.

Use a trusted, consistent SFTP server and a stable source path. PairFinder checks
the regular-file type and available metadata at listing, on the opened handle
and on the pathname before publication, then checks the byte count. SFTP v3
exposes neither a no-follow open flag nor stable inode identity, so a live path
can change between those operations and a same-metadata replacement or edit can
go undetected. See the [SFTP v3 protocol draft](https://datatracker.ietf.org/doc/html/draft-ietf-secsh-filexfer-02).

Choose **Upload…** in the SSH browser, pick one regular file starting from
the active local pane, and review the local path, SSH host alias and full
remote path before choosing **Upload**. PairFinder rechecks the local file and
writes it to an owner-only staging directory on the SSH host. Publication
requires the OpenSSH hardlink extension and a destination filesystem that
supports hard links. An existing item at the destination is skipped, even
when it appears during the upload. Keep the remote destination and its
ancestors under your control during the transfer.

**Cancel Upload** ends the SSH connection. PairFinder tries to remove its
staging directory when the session is still usable. If it can’t verify cleanup,
it reports the possible remote staging path. If publication was in progress
when the connection closed, check the reviewed destination before retrying.
The final name is only created after transfer and verification.

Uploads and downloads show copied bytes against the file size during transfer,
then show verification until publication succeeds. When using **Send To** from
an SMB share opened in PairFinder, the saved SSH workflow checks that share
before each upload review and confirmation. If it disconnects or changes,
reconnect to the share and open **Send To** again.

Set `PAIRFINDER_SFTP` to use a custom adapter path.
The upload and download round trip passed against an isolated loopback OpenSSH
server with temporary keys and a pretrusted host identity. It checked that
confirming a preview was required before writing the destination, then
verified matching bytes in both directions.

The packaged app on macOS 27.2.1 (26B131) verified **File → Browse SSH…** at a
900-point window width. The native browser showed the configured alias, listed
its remote login folder and a nested folder, and offered **Up** and **Refresh**.
Its file and folder pickers started in the active local pane. Both directions
showed the exact paths for review before copying byte-identical files. A second
download skipped the occupied destination. During a throttled download,
**Cancel Download** closed the connection after 32 KiB had staged and removed
the local stage without publishing a file. The remote source retained its
bytes. **Disconnect** returned to the alias field. Separate connections with
an unauthorized identity and a mismatched host key showed their respective
errors. The fixture passed a temporary client configuration to OpenSSH and
retained strict host checking.

Choose **Google Drive…** to browse an existing rclone remote. Set up each
account separately in rclone with the `drive.readonly` scope. Use
names that identify the account and location, such as `Personal Drive`
and `Work Team Drive`. For a restricted team folder, configure a Shared Drive
remote with the team account and set its root folder ID to the authorized
folder. Follow the [rclone Google Drive setup guide](https://rclone.org/drive/).
For new interactive setups, use your own or your organization’s
[Google Drive OAuth client](https://rclone.org/drive/#making-your-own-client-id).
rclone is retiring its shared client ID during 2026.
PairFinder discovers configured Drive remote names through `rclone listremotes
--json`. rclone handles sign-in and token refresh. PairFinder browses the chosen
folder one level at a time and never synchronizes a drive.
Set credentials and folder scope on each named remote. PairFinder ignores
Drive-wide `RCLONE_DRIVE_*` environment defaults so they cannot reroute the
selected account or widen its configured folder.
rclone uppercases remote names in `RCLONE_CONFIG_<REMOTE>_*` variables. If two
remote names share an uppercase form and a shared override is set, PairFinder
blocks browsing, preview, and download for those remotes. Rename one remote or
move the override into the intended remote’s rclone configuration and unset the
environment variable.
PairFinder also ignores shell-wide rclone listing and file selection filters.
The browser lists the selected folder and reads only the reviewed file for
preview or download. The remote's configured scope and permissions still apply.
Remotes configured only with `drive.metadata` or `drive.metadata.readonly` can
browse folders and file metadata. To enable **Preview Text** and **Download…**,
configure and reconnect the remote in rclone with the `drive.readonly` scope.

Pick a remote, optionally enter a relative folder path, and choose **Browse**.
The folder header identifies the configured location, such as My Drive or a
configured folder in a Shared Drive. PairFinder combines the selected remote's
[redacted rclone configuration](https://rclone.org/commands/rclone_config_redacted/)
with any location settings applied specifically to that remote through the environment.
The remote name and path stay visible when that configuration cannot be classified.
**Up** stops at that path. In the browser and destination picker, **Up** and
**Refresh** verify previously reviewed Drive folder IDs before showing the
listing. Browse again and select the folder if it changed.
Switching remotes clears the previous folder and
preview and cancels its request. Preview and download approvals belong to the
listing in which the file was selected. Select it again after switching folders
or accounts, even if both accounts list the same Drive file. Folder listings are
limited to 5,000 entries and 2 MiB of metadata. Shortcuts, Google Docs exports, ambiguous duplicate
names, and unsupported path components are omitted. An incomplete provider
listing prompts you to check the account and refresh.

**Preview Text** shows up to 32 KiB of a UTF-8 text file after reading and verifying
the selected revision in memory. If Drive reports `application/octet-stream` or
omits the MIME type, PairFinder recognizes common text extensions such as `.txt`,
`.md`, and `.csv`. Preview supports files up to 8 MiB and rejects files with NUL
bytes. If a verified file cannot be previewed, it stays selected in the current
folder. **Download…** lets you review the selected file and local destination
before copying a single file up to 512 MiB. Both check the source identity, byte
count, and SHA-256 from Google Drive. When you open a folder from a listing, both
actions also verify that the path still points to the selected Drive folder
before and after reading the file. Browse its parent and select the folder again
if it changed.
PairFinder checks that the local folder chosen for the review is
still the same directory before it reads the file and again before publishing
the download. Choose the destination again if the folder changed. The download
creates the reviewed destination without replacing an existing item and requires
a destination filesystem that supports hard links.
A transfer that reports a provider error produces no preview or published file.
**Cancel Request** discards an unpublished download.
An abrupt process kill can leave a private `.pairfinder-cloud-*` staging
directory in the selected download folder.

Use rclone 1.68 or later in `PATH`, `/opt/homebrew/bin`, or `/usr/local/bin`. Set
`PAIRFINDER_RCLONE` to an absolute executable path for another installation.
`PAIRFINDER_CLOUD` can point to a custom PairFinder adapter. Mac downloads from a
remote root or typed path use `download-reviewed` with the expected local
directory identity. For a folder opened from a listing, the adapter must accept
the additional folder ID after the file’s SHA-256 in `preview`. Downloads use
`download-reviewed-in-folder` with the folder ID after the local directory
identity and before any protected paths.
The adapter was checked with rclone v1.76.0 and two synthetic accounts on a
local HTTPS fixture.
The check covered personal and restricted Shared Drive listings, cross-account
selection rejection, verified preview and download, revoked access, and a
truncated transfer. Live Google Drive sign-in and permissions remain unverified.

To copy from a mounted SMB share to Google Drive, configure a separate rclone
Drive remote with upload access. For a team drive, select that Shared Drive in
rclone and restrict its configured root to the intended team area. In
**Send To → Manage Destinations… → Add Google Drive Folder…**, browse that remote
and save a subfolder. Use a remote in the rclone configuration file. The picker
browses live folders inside the configured root. When PairFinder can read the
remote’s rclone settings, it checks for an OAuth scope that allows file creation,
such as `drive` or `drive.file`, before saving a destination, reviewing a copy,
or uploading. An omitted or blank scope uses rclone’s `drive` default. The
granted token scope and the account’s permissions in the selected folder still apply.
PairFinder checks that the path still points to the folder you browsed before
saving its ID, then checks again when reviewing and confirming an upload.
Browse again if the folder changed.
The remote root, folder shortcuts and ambiguous folder names are unavailable as
destinations.

Select one regular file on the SMB share and choose the saved Drive folder under
**Send To**. Review the source, verified Google Drive account, rclone remote,
destination, exact copy name and relay costs, then choose **Copy to Google Drive**.
The review shows the account email or, when available, the display name returned
by Drive. If Drive provides neither, the review shows **Verified account details
unavailable**. PairFinder keeps that account label in memory for the review.
PairFinder keeps the original and stages up to 512 MiB in a private folder inside
the macOS per-user temporary
directory. Staging and upload can run for up to five minutes each. Folder
checks cover up to 16 levels, with a limit of 5,000 entries and 2 MiB of metadata
per listing. The upload uses network data and applicable Drive storage and
upload quotas.
For a source share opened from PairFinder, a disconnect expires the relay
review even if the same share returns. Reconnect and open a new review before
copying. PairFinder checks the cached source mount before starting the review
and again before launching the upload.

Each review uses a new copy name containing a random identifier. PairFinder
shortens long filenames at UTF-8 character boundaries to fit the 255-byte copy
name limit. It keeps the final extension when there is room for the extension
and part of the stem.

PairFinder checks the folder and exact name in Drive before reading the SMB file
and again before uploading. The name check includes Google Docs and shortcuts.
An observed collision or a reported folder or search error stops the transfer.
The upload looks for live files inside the reviewed folder ID, even if the
rclone remote is configured to show shared, starred, or trashed files. Only one
upload for a review can run on this Mac at a time. The review binds the copy to
the authenticated Drive account for the selected rclone remote. The helper
verifies that account before creating a new object inside the reviewed folder
ID. If you reconfigure the remote for a different account, reopen the review
before copying. If another writer creates a file of the same name after the
preflight check, Drive can keep both objects and the other file’s contents are
preserved.
A folder moved during upload can receive the file at its new path. PairFinder
reports verified contents when the folder path still resolves to the reviewed ID
and Drive lists one object with the exact name, size, SHA-256 and upload marker.
If Drive lists multiple matches, PairFinder reports the collision and asks you
to check the reviewed name before retrying. The marker is stored as a Drive
file property.
Cancellation removes local staging data. A lost connection or cancellation
after upload starts can leave a Drive object at the reviewed name. PairFinder
disables automatic retries for the create request. Choose
**Check Drive for Copy** in the review to search the saved folder for that name
using the Google Drive account you approved. Reconnect that account if the
rclone remote now signs in to a different account. This read-only check works
if the SMB share is offline. It reports how many exact matches Drive returns
and leaves the transfer unconfirmed. Check again before retrying if Drive shows
no match.
PairFinder offers no remote undo or resume.
Force-killing the adapter or shutting down the machine abruptly can leave a
private `.pairfinder-relay-*` directory in the system temporary folder.

A create-only helper must be available to review, upload, or check a copy. The
adapter looks beside `pairfinder-cloud` for `pairfinder-drive-create`. To use a
trusted helper at a different location, set `PAIRFINDER_DRIVE_CREATE` to its
absolute executable path. This setting takes precedence over the bundled
helper, so correct the path or unset it if PairFinder reports it unavailable.
To build the standalone helper from the repository root with Go 1.26 or later:

```sh
cd connectors/drive-create
GOTOOLCHAIN=local GOWORK=off GOFLAGS='' CGO_ENABLED=0 \
  go build -mod=readonly -o /absolute/path/pairfinder-drive-create .
PAIRFINDER_DRIVE_CREATE=/absolute/path/pairfinder-drive-create \
  /absolute/path/PairFinder.app/Contents/MacOS/PairFinder
```

The helper’s `--describe-account` mode reads the fingerprint and optional account
label from one Drive request. Older helpers with `--identify` can still verify
the account and show **Verified account details unavailable**. Reopen reviews
made with an older adapter. CLI callers must take `sourceIdentity`, `size` and
`accountIdentity` from a `relay-review` response with `createOnly: true` and pass
them to
`relay-upload REMOTE FOLDER FOLDER_ID SOURCE NONCE SOURCE_IDENTITY SIZE --create-only ACCOUNT_IDENTITY`.
Browse, preview, download, saved destinations and exact-name copy checks use
the existing rclone installation.

A macOS 27.2.1 (26B131) loopback check ran `pairfinder-cloud` with rclone
1.76.0 and the create-only helper across a real read-only SMB2 mount and a
synthetic HTTPS Drive provider. The helper used a fixture TLS certificate
trusted only in its test process. The relay browsed and pinned the Shared Drive
folder, verified a 45-byte copy by name, size, SHA-256 and transfer marker, and
preserved the original. A changed folder ID, a read-only account, an existing
name, a concurrent duplicate, and a provider permission denial all stopped
confirmation. When the provider committed the file and closed the connection,
the relay reported an unconfirmed upload. The exact-name check found one match
after the SMB mount was removed. Cancelling a stalled upload reaped the helper
and removed the local stage.

A hidden SwiftUI host exercised the native sheet's review, approval, stop and
copy-check actions against a local adapter fixture. The adapter received the
same source, account and pinned destination for review, upload and check.
The sheet withheld upload until approval, kept its Stop Upload control
disabled until the adapter exited, and offered the copy check after a
cancelled upload even when the adapter returned a success reply. A one-match
reply left the copy check available. With an approved upload and a matching
success reply, the sheet offered only Close. These tests use AppKit controls to
exercise the sheet's SwiftUI actions.

On 2026-12-21, a visible check on macOS 27.2.1 (26B131) used the packaged
release executable from `5237565`, a real read-only loopback SMB2 mount, and
synthetic Google Drive replies through `PAIRFINDER_CLOUD`. PairFinder saved
`fixture-team-drive:Relay Review` from the Shared Drive picker. Selecting it
from **Send To** for the mounted `Quarterly report.txt` showed its full SMB
path, account, folder, generated copy name, 45-byte transfer size, 512 MiB file
limit, and “5 minutes each for staging and upload” before approval. The route
read “SMB share → private temporary storage on this Mac → Google Drive (create
only).” The sheet also showed potential charges, quotas, and recovery limits.

The synthetic verified reply displayed “Verified the file contents at the
reviewed Google Drive path.” and offered only **Close**. In a second review,
the held adapter exited on a fixture teardown marker before **Stop Upload**
could be exercised. The sheet displayed “The upload could not be confirmed.
Check Google Drive for the reviewed copy name.” **Check Drive for Copy** then
displayed “Drive found one item with the reviewed name. The transfer remains
unconfirmed.” The adapter received the same source, account, pinned folder ID
and review token for that review, upload and lookup. The SMB file still matched
the original bytes. The production Rust, rclone and Go transfer was exercised
in the separate loopback check above.

A fresh packaged release from `5ebd385` on the same Mac completed the visible
**Stop Upload** check with a read-only loopback SMB2 mount and a synthetic
Drive adapter. The sheet showed “Stopping upload…” and disabled **Stop Upload**
while the adapter stayed alive for 18.8 seconds after receiving the stop
signal. **Check Drive for Copy** appeared only after the adapter exited. Even
with a success-shaped reply, the sheet showed “Upload cancelled. Check Google
Drive for the reviewed copy name before retrying.” The exact-name check found
one synthetic match and kept the transfer unconfirmed. The review, upload and
lookup used the same source, account, pinned folder ID and review token. The
45-byte original was unchanged. Acceptance with a production NAS and live
Shared Drive credentials remains open.

Choose **SMB…**, enter an address like `smb://server/share`, then choose
**Connect**. Enter account details in the macOS sign-in prompt if it appears.
Use **Cancel** to stop a pending connection. PairFinder opens the mounted share
in the pane selected when you opened the dialog. For a share already mounted
through macOS, you can also open it using **Volumes**.

The mounted path is browsed on demand. Press Space on a selected file to
preview it. Open a local folder in the other pane and choose **Copy to Other
Pane…** to copy a regular file there. The copy dialog shows the host and how
many bytes have been staged locally, then reports the outcome once the copy
is published. Use **Cancel Copy** to request cancellation before publication.
An unresponsive share can delay cancellation. Use Finder to eject a mounted share.
After macOS reports an unmount, PairFinder clears the disconnected pane’s
file list and keeps that path unavailable through refreshes and navigation.
When macOS reports a mount at the same path, PairFinder relists the folder if
the pane is showing it. For SMB shares opened from PairFinder, automatic
relisting requires the cached mount source to match. If another volume uses
that path, Retry keeps the disconnected folder unavailable. Reconnect to the
original share or select the mounted volume explicitly in **Volumes**.
If a remembered SMB share disconnects while a pane file operation is awaiting
approval, reopen the operation after reconnecting. PairFinder checks the
remembered SMB mounts of the participating panes before launching each helper step.
An operation already running can still be delayed by an unresponsive share.
If a network listing stops responding, choose
**Choose Network Folder…** and confirm the folder shown in the macOS picker to
grant access and retry the same pane. Choose **Reconnect…** next to the host to
reconnect from PairFinder. Confirm **Reconnect** to open the share root in the
same pane, even if macOS assigns a new mount path. A pane remembers the SMB
shares opened from PairFinder, including shares in other tabs. Restored windows
and named workspaces keep the credential-free share address and a fingerprint
of the cached mount source for shares in saved tab histories. A restored path
stays unavailable unless the same source is mounted there. Use **Retry** if it
has returned, or **Reconnect…** to reconnect with macOS sign-in. Older saved
tabs without this metadata keep their existing path-based behavior. The SMB
check covers address validation, mount outcomes, and path matching before and
after reconnecting. A headless pane test
simulates unmounting and remounting during a stalled listing and checks that the
other pane keeps its rows, selection and history. A local fixture also checks
that Retry and Back keep the disconnected path unavailable until remount.

A separate macOS test used an isolated loopback SMB2 server. The mount refused
incorrect credentials and the read-only share refused a write. The app listed
the share and showed file metadata with Space. The file-operations adapter
copied matching bytes from the mount. A forced detach during a staged copy
waited on SMB and exceeded the fixture's 28-second unmount timeout. After the
test server restarted and the detach completed, no partial destination or
staging directory remained. An explicit remount restored journaled copies.
A packaged macOS loopback run also recovered a timed-out remount listing in
the same process after the folder picker was confirmed. Cancelling the picker
kept the error visible. The native copy review required approval of the
remote source and local destination before publishing matching bytes.

On macOS 27.2.1 (26B131), **SMB…** opened an authenticated, read-only loopback
SMB2 share in the selected right pane. The left pane kept its local folder and
still listed its original file. The initial network listing timed out.
Confirming the mounted root in **Choose Network Folder…** restored the listing.
Space showed the exact text of a 38-byte remote file. The copy review showed
the host, source and local destination, and published 38 matching bytes. A
throttled 128 MiB copy showed 1,048,576 of 134,217,728 bytes staged before
**Cancel Copy** was pressed. The sheet reported cancellation, the destination
had no partial file or staging directory, and the source bytes were unchanged.

Production NAS behavior remains release acceptance work.

Choose **Exact Duplicates…** to scan the active pane’s local folder and
subfolders. The scan groups files by size and sampled content, then compares
candidate matches byte for byte. The sheet reports potential and verified
duplicate bytes, counting the logical bytes beyond one file per group. It
shows up to 100 verified groups and eight paths per group. Use **Cancel** to
close the sheet and stop the scan.

The scan skips symbolic links, hard-linked files, Finder aliases, special
files and entries on other volumes. It reports unavailable or changed entries
and partial coverage when it reaches the limits of 250,000 entries, 64 directory
levels or 32 GiB of content reads. The read-only scan uses a live filesystem.
Set `PAIRFINDER_DUPLICATES` to use a custom adapter path. Run
`target/debug/pairfinder-duplicates /absolute/path/to/folder` for the full JSON
report.

Choose **Recovery** in the toolbar, then select an existing private folder on
the same volume as the items with no extended ACL. **Move Item to Recovery…**
confirms the active pane's selected file or folder and shows the recovery ID
after moving it. With multiple items selected, review the paths and move the selection.
The review records each item's identity when the sheet opens. A replacement at
the same path stays in place and can be selected in a new review.
Recovery remembers the last folder it verified after you chose it. Open **Recovery**
after relaunch to restore one or more items to their original locations. If the
folder is unavailable or has changed, reconnect the original volume or choose a
private Recovery folder. Select one record to enter an alternate absolute path. Stop
a batch after the active item and check each result in the sheet. Restore preserves any
file already at the destination. Set `PAIRFINDER_RECOVERY` to use a custom adapter path. See
[Safe Delete and Recovery](../../docs/recovery.md) for setup and filesystem
requirements.

On macOS 27.2.1 (26B131), the packaged app at `0d7c69a` remembered a private
Recovery folder on a disposable HFS+ disk image. After detaching the image and
relaunching, the Recovery sheet reported the missing folder, disabled the move,
and offered **Choose Recovery Folder…**. Canceling the picker preserved the
selected file byte-for-byte. Choosing an owner-only folder on the source volume
and approving the move put those same bytes in that folder's Recovery record.

Writing 49,111,040 bytes to a filler file on the 48 MiB image left zero bytes
available there. The approved move reported **No space left on device**. The source bytes stayed
intact and the chosen Recovery folder remained empty. The picker still offered
**Cancel**. After freeing the fixture's allocation, explicitly choosing a second
private folder on the same volume and approving the move recovered the exact
bytes. Neither failure offered a Trash or permanent-delete action.

Select files or folders in one pane and choose **Cold Storage…**. Select an archive
folder outside the selection, preferably on a separate disk. Review the included
paths and choose **Create Verified Archive**. PairFinder checks the selection
again and compares SHA-256 digests of the copied regular-file data before
publishing a new version. Each version stores the original relative tree,
including empty folders, with a verification manifest. Originals stay in place.
PairFinder keeps every archive version until the user manages it outside the app.

After verifying a single-file archive on a separate volume, choose **Review
Original Retirement…** to review the exact original, archive, and private
Recovery folder. **Move Original to Recovery** rechecks the archive and the
original before moving the file. Use the resulting Recovery ID to restore it.
Recovery keeps the file on its original volume. After closing Cold Storage or
relaunching PairFinder, you can reopen the review from the eligible file version
in **Search Catalog** if its catalog record contains a retirement receipt.

In Spring Cleaning, select an archive candidate and choose **Review in Cold
Storage…**. The archive review starts with that one file and its path relative
to the reviewed folder. Choose the destination and approve the verified copy
in Cold Storage. The source stays in its original location.

Choose **Search Catalog** to find archived paths and versions with the archive
disk disconnected. PairFinder keeps the catalog under Application Support at
`PairFinder/ArchiveCatalog`. To restore a selected file or folder tree, reconnect
its archive at the recorded path, choose a destination folder, and use **Keep
Both** or choose another folder if the name already exists. Missing verification
data, inconsistent manifests and damaged selected files block restoration.

During archive creation or restore, **Cancel Transfer** requests a stop while
PairFinder is copying or verifying. A cancelled transfer removes its private
staging data. If publication already began, PairFinder reports the actual
outcome. An unresponsive volume can delay the cancellation check.

Run `bash tests/check_native_cold_storage_cancel.sh` from an
Accessibility-authorized terminal in an unlocked macOS session. The check
opens a stock developer bundle with a unique identifier and disposable home.
It seeds an existing verified archive and offline catalog entry, opens Cold
Storage from the exact fixture selection, and approves the exact archive
folder. A fixture-only shim holds the packaged archive helper after it copies
the first of two files. The check presses **Cancel Transfer** after comparing
the staged bytes to the source, then releases the helper after the UI reports
the stop request. It checks the cancellation acknowledgement and the source,
archive and catalog snapshots. Add `--fixture-only` to exercise the pacing,
helper and snapshot checks without opening a window.

Cold Storage requires UTF-8 names, trusted local paths and a destination
filesystem with exclusive rename and an owner-only staging folder. Inherited
macOS ACLs on the staging folder stop the copy before it writes file data.
A selection containing links, special files,
unreadable entries, or another mounted volume fails the preview. The copy
preserves regular-file modification times and permissions and copies file
extended attributes on macOS. Verification covers regular-file data bytes.
Directory metadata and hard-link relationships are outside this format. An abrupt
termination can leave a private staging folder at the destination. Set
`PAIRFINDER_ARCHIVE` to use a custom adapter, or run
`target/debug/pairfinder-archive --help`.

Select one file in each pane and choose **Text Diff…** to read aligned lines with
their original line numbers and line endings. The diff accepts UTF-8 regular
files with LF or CRLF on trusted paths, up to 512 KiB and 2,000 lines per file
and 8 KiB per line. The sheet reports which inputs exceeded a limit or could not
be read as text. It skips the whole diff in those cases or when alignment
exceeds 250 ms. Closing the sheet cancels the diff worker. The CLI takes two paths
and returns JSON. Set `PAIRFINDER_DIFF` to use a custom adapter path.

From **Text Diff…**, choose **Choose Base for Three-Way Merge…** and pick
the common original. PairFinder combines independent line changes and shows
the base, left and right text for each conflict. Use one version or apply an
edited resolution, then review **Merged Preview**. Enter a new filename and
choose **Save New File…** to pick a folder. Saving requires a private staging
directory and a volume that supports exclusive rename. A name collision leaves
the existing file in place and lets you choose another name. Cancelling
discards the draft. The same text limits apply to all three inputs. The CLI
form is `pairfinder-diff --three-way base-file left-file right-file`.

To compare images, select one file in each pane, open **Compare**, and choose
**Image Overlay…**. The viewer centers the images, reports their original pixel
dimensions, and lets you adjust the right image's opacity and position. It reads
the first frame of supported images up to 32 MiB and 80 megapixels and renders
downsampled previews. Compare trusted files. An unreadable or unsupported input
shows guidance without changing the source.

A native macOS check opened the overlay from Compare with a 96 × 64 PNG and
a changed 144 × 96 PNG. It verified the original dimensions, adjusted the
named alignment and opacity controls through accessibility, reset the
alignment, and obtained a visual similarity result. A text file in one pane
showed the PNG or JPEG fallback. All inputs retained their original bytes.

Choose **Assess Visual Similarity** to compare the two loaded previews with
[Apple Vision feature prints](https://developer.apple.com/documentation/vision/analyzing-image-similarity-with-feature-print).
A smaller distance indicates closer visual features. Inspect differences in
crop, edits and resolution before choosing which versions to keep. A distance
does not establish file equality, identify an original, or trigger file changes.

For several variants in one pane, select 2–12 files and choose **Review Photo
Variants…**. Each suggested group requires close Vision evidence between every
pair of files. Other pairs remain available for comparison. The review shows
each file's dimensions and format. A higher-resolution suggestion requires
close visual features and the same aspect ratio. Use the overlay to check
framing, edits, and image quality before choosing which versions to keep. The
review works on local files and preserves every input.

For video, select 2–6 downloaded MP4, M4V, or MOV files in a local pane and
choose **Review Video Variants…**. The review shows resolution, encoding, and
duration. For clips within 0.25 seconds of each other, it compares samples near
20%, 50%, and 80% of their timelines. Each pair in a suggested group needs close
visual evidence at all three positions. The frame view shows the sampled times
and individual Vision distances. Play the clips to check edits, motion, audio,
and encoding quality before choosing a keeper. The suggested groups and
higher-resolution candidates are based on visual evidence and metadata.

Review reads up to 64 MiB from each selected clip and supports self-contained
files with one video track, up to 8192 pixels per side and 33.6 megapixels per
frame. Large files can still be sampled via seeks. Unsupported files and
missing comparisons appear in the review. Closing the sheet requests
cancellation. The review leaves source clips untouched.

Select a PDF in each pane and choose **Compare → PDF Overlay…**. Choose each
page independently so you can line up documents after a page was inserted.
Pages with different dimensions render on the same canvas at a common scale.
Adjust the right page's opacity and position to inspect differences in text,
scans and graphics. The preview uses the PDF bytes read when you opened it.
Reopen after an external edit. Choose unencrypted PDFs up to 16 MiB and 1,000
pages each.

Select a `.json` file in each pane and choose **Compare → JSON Fields…** to see
changes by field path. The comparison ignores object key order and compares
array elements by index. It preserves number spelling and distinguishes missing
values from `null`. Choose UTF-8 JSON files up to 512 KiB each with unique keys
within each object. Compare leaves both files intact. See the format limits and
remaining evaluation for Word and spreadsheets in the
[specialized comparison guide](../../docs/research/specialized-comparison.md).

Select a CSV file in each pane and choose **Compare → CSV Cells…**. PairFinder
compares values by record and column, including quoted and multiline cells.
Empty cells and missing cells appear separately. The comparison treats formulas
as text and keeps both originals intact.

Select a local DOCX file in each pane and choose **Compare → Word Body Text Diff…**
to compare extracted body text. If either file is OpenDocument Text (.odt),
select a local ODT or DOCX in the other pane and choose
**Compare → Document Body Text Diff…**. The files can have different names and
live in different folders. The preview reports omissions for each affected file
and leaves both originals intact. **Text Diff…** in the browser also opens the
document body comparison for these selections.

Space in a file pane toggles the preview beside the two panes. It follows the
active pane's selection and shows file size and modification time. The preview’s
**Close** button returns keyboard focus to that pane. Local text,
images, PDFs, and audiovisual files use macOS Quick Look. For mounted shares,
PairFinder previews supported UTF text up to 128 KiB and supported raster images
or the first page of a PDF up to 8 MiB in memory. Larger files and other mounted
formats show file details when available. A timed-out request shows an error
or available file details. macOS unmount notifications clear the affected preview.

Supported local MOV, MP4, M4V, WAV, MP3 and M4A files can also show duration
and, for video, display dimensions. Those properties load separately from
Quick Look. In a packaged-app check, a two-second 320 × 180 MP4 and a one-second
WAV showed the correct values. Switching files cleared the old dimensions,
and neither file changed.
Metadata is fetched off the UI thread and results from cancelled selections are
discarded. Each window runs up to two file-details requests at a time and retains
only the latest waiting selection, including across preview close and reopen.
One blocked filesystem call leaves a slot for a new selection. If both calls
remain blocked, the newest preview waits while pane navigation remains usable. Quick
Look support depends on macOS and installed preview providers. Quick Look is
created only while preview is open and may perform its own provider work.

SwiftUI and AppKit remain the provisional choice pending live VoiceOver
verification in issue #3. The local foreground benchmark met both
[large-directory timing targets](#local-foreground-acceptance).
Ordinary rows arrive in filesystem order while
listing continues. Rows for symbolic links arrive after their targets are
checked, so a slow target does not hold back ordinary rows. A background sort
orders the rows by filename once the listing finishes. If you scroll while rows
arrive, the final sort keeps the first visible row at the same position when
there is room to scroll. An unscrolled pane stays at the top. A loading indicator
marks incomplete results, and a failure keeps received rows visible with an
incomplete-listing error. If an entry's metadata is unavailable, the listing keeps
the entry and reports the failure after visiting the directory. Each pane has at
most one listing subprocess. When superseded or the window closes, it receives SIGKILL
and the worker waits to reap it. If the operating system cannot terminate a
process stuck in filesystem I/O, that pane waits for it before starting the most
recent request; the other pane remains usable.
The shell still needs broader undo coverage, live Finder Services acceptance, folder
copies and incoming drag moves.

After the direct listing process exits, the worker drains currently available
output without waiting for descendants to close inherited pipes. It stops after
250 ms or 4 MiB of post-exit output and reports an error if output continues
past either limit. Descendants are not terminated by the worker; the bundled
listing adapter does not create them.

## Scheduled folder review

Open **Scheduled Reviews → Manage Schedule…**, choose a local folder, then select
**Authorize Review** in the folder picker. PairFinder reviews one folder each hour
while the app is open. New top-level files and the return of the approved folder
can trigger earlier reviews. The app checks for changes every ten seconds and
responds to macOS mount and wake notifications.

The review reports counts and timestamps in **Review History**. It checks up to
10,000 direct entries on the approved volume and marks incomplete results.
It skips links and nested contents. An offline folder is retried at the approved
location. A replaced folder or a permission denial expires its grant. File
changes still require a separate manual action or the native approval flow.

A macOS test with disposable APFS disk images exercised the production
review model and actual workspace notifications. Detaching and remounting
the original volume triggered offline and arrival reviews before the polling
interval for both an approved child folder and the mount root. The review
kept the root grant while the mount point exposed its backing directory and
expired it when a different APFS volume mounted there.

**Pause** and **Resume** control the schedule. **Stop All Scheduled Reviews**
overrides the schedule until re-enabled. **Revoke Access** clears the grant and
keeps the history. The grant, pause and stop state, and last 100 outcomes stay
on this Mac across relaunches.

On macOS 27.2.1 (26B131), the packaged app at `e080673` authorized a
disposable APFS folder through the native picker and showed the next run and
initial outcome. A new top-level file produced one history entry and kept the
next run unchanged. **Pause** suppressed reviews until **Resume**. The menu’s
**Stop All Scheduled Reviews** persisted across relaunch and suppressed reviews
until **Allow Scheduled Reviews**. After **Revoke Access** and another relaunch,
the grant was cleared and history retained the revocation and prior outcomes.
All fixture filenames and contents matched the expected tree.

In the **Saved Pair** tab, authorize a saved comparison to recheck its two
folders hourly. Choose **Recheck Now** to refresh the read-only impact preview,
including after restoring access to a folder. Choose **Open Fresh Copy Review…**
to compare the currently approved folders again and review copies before
applying them.

## Listing benchmark

Build the optimized adapter and run `python3 tests/benchmark_listing.py
target/release/pairfinder-list` from the repository root. The script creates and
removes a temporary directory of 100,000 empty files, checks every output record,
and reports process start to first output and completion over three trials.

On 2026-12-18, an Apple M4 Mac mini with 24 GiB memory, macOS 27.2.1 (26B131),
and local APFS solid-state storage produced first-output times of 0.263, 0.003,
and 0.003 seconds, and completion times of 0.519, 0.236, and 0.238 seconds.
The fixture had just been created; caches were warm and were not cleared. These
measurements exclude the UI and do not establish cold launch, scrollability,
keyboard responsiveness, or disconnected-share behavior. The release build
succeeded with a toolchain warning that debug-info stripping failed.

On 2026-12-20, the same Mac streamed all 100,000 records through the optimized
Swift listing worker. The first complete record reached the main queue at
0.272, 0.006 and 0.004 seconds. Full handoff took 0.924, 0.530 and 0.389 seconds.
A main-queue timer scheduled every 16 ms had longest gaps of 23, 24 and 23 ms.
The warm-cache fixture timed record delivery. Native window rendering, scrolling
and real stalled-share measurements remain release acceptance work.

An accessibility probe on the same Mac opened a freshly created 100,000-entry
APFS folder in the development bundle. Sampling the main thread showed SwiftUI
rebuilding rows and evaluating file context menus while entries arrived.
PairFinder now coalesces row updates and builds context menus for the invoked
selection. In the follow-up run, the first accessibility window appeared at
1.547 seconds. The probe reached its timeout before it could measure a usable
row or a scroll response.

After switching the panes to reusable AppKit table rows, a probe on the same
Mac used three cold processes and the same newly populated, cache-warm APFS
fixture. It sent a folder-open event to the development bundle and measured
from that request. Scrolling uses the native scrollbar and was confirmed by
reading a different visible filename. Selection through accessibility returned
exactly one selected row in all three trials.

| Trial | First accessible window | First visible file | Scroll confirmed | All 100,000 rows |
| --- | ---: | ---: | ---: | ---: |
| 1 | 2.459 s | 2.541 s | 2.565 s | 3.951 s |
| 2 | 1.261 s | 1.360 s | 1.369 s | 2.623 s |
| 3 | 0.994 s | 1.064 s | 1.083 s | 2.203 s |

These end-to-end trials include opening the app and locating the table through
accessibility. Two folder-open events in an already running app confirmed
scrolling at 0.945 and 1.168 seconds and delivered the full listing at 2.475
and 2.790 seconds. A third warm trial confirmed scrolling at 1.294 seconds
and delivered the full listing at 2.895 seconds while a test listing adapter
held the other pane's process. These trials simulated a stalled listing. A
disconnected network share still needs a live check.

Three further trials in the development bundle used the left pane's native
**Up** button to go from a child directory to the 100,000-entry folder. The
probe started the navigation timer just before pressing **Up** through
accessibility. It confirmed scrolling by reading a different visible filename
after moving the native scrollbar. Each run selected one row through
accessibility. The fixture was cache-warm on the same Mac and APFS volume.

| Trial | Accessible window after launch | First visible row after Up | Scroll confirmed after Up | All 100,000 rows after Up |
| --- | ---: | ---: | ---: | ---: |
| 1 | 1.424 s | 0.065 s | 0.078 s | 1.234 s |
| 2 | 1.091 s | 0.072 s | 0.086 s | 1.157 s |
| 3 | 1.204 s | 0.075 s | 0.087 s | 1.585 s |

These in-pane trials met the one-second navigation target. The slower
cold folder-open trials and live disconnected-share check remain open
in issue #10.

The app now routes the first single-folder open during launch into the left
pane of the initial browser. On the same Mac and cache-warm fixture, three
cold-process folder opens produced an accessible window at 1.269, 0.873,
and 0.878 seconds. The probe confirmed a scrollable viewport at 1.346, 0.976,
and 0.985 seconds and a complete 100,000-entry listing at 2.621, 2.123,
and 2.152 seconds. SwiftUI still created two browser windows on those launches.
Two trials met the one-second end-to-end scroll target.

The optimized bundle built with `--release` was measured on the same
cache-warm APFS fixture. These timings include the external folder-open event
and the accessibility check.

| Trial | First accessible window | First visible row | Scroll confirmed | All 100,000 rows |
| --- | ---: | ---: | ---: | ---: |
| 1 | 1.590 s | 1.669 s | 1.705 s | 2.048 s |
| 2 | 1.040 s | 1.196 s | 1.204 s | 1.527 s |
| 3 | 1.260 s | 1.402 s | 1.415 s | 1.901 s |

On 2026-12-21, the native adapter switched to using the file type reported by
directory enumeration when available. It still looks up symlink targets to
identify browsable folders. On the same M4 Mac mini and internal APFS SSD, the
optimized adapter completed the 100,000-file benchmark in 0.344, 0.084 and
0.082 seconds. The prior adapter recorded 0.713, 0.408 and 0.407 seconds in a
separate run. Each run used three processes and a freshly populated,
cache-warm fixture. First output arrived at 0.262, 0.004 and 0.005 seconds with
the updated adapter and at 0.272, 0.007 and 0.008 seconds with the prior adapter.

The optimized app with single-folder launch routing fixed used three cold
processes and the same freshly populated, cache-warm APFS fixture. The probe
timed a background Launch Services folder-open request through accessibility
with window restoration disabled and a disposable home directory. Each trial
opened one browser. The probe moved its scrollbar and confirmed that the first
visible filename changed. A subsequent warm one-folder request added one
browser, and a warm two-folder request added one comparison window.

| Trial | First accessible window | First visible file | Scroll confirmed | All 100,000 rows |
| --- | ---: | ---: | ---: | ---: |
| 1 | 0.926 s | 1.026 s | 1.064 s | 1.646 s |
| 2 | 0.715 s | 0.856 s | 0.915 s | 1.560 s |
| 3 | 0.615 s | 0.785 s | 0.816 s | 1.073 s |

All three trials met the 1.5-second launch target. Two met the one-second
end-to-end scroll target.

### Optimized release folder-open check

From the repository root, run `bash tests/benchmark_native_listing.sh` on macOS
from a terminal with Accessibility access. The script builds the optimized
bundle, creates 100,000 empty regular files on local APFS and runs seven new
processes against that folder. Pass a number to change the trial count. Each
trial starts with a temporary home and window restoration disabled. The clock
starts at the foreground Launch Services folder-open request. The probe
verifies the launched bundle and process. It waits for the left pane's location
to resolve to the exact fixture before timing visible rows or moving the native
scrollbar. It confirms a different visible filename after scrolling and waits
for all 100,000 rows in the same browser. A trial reports timings only when
that browser is the sole window and still shows the fixture. These are
Accessibility observations with a 5 ms polling interval.

Run `bash tests/benchmark_native_listing.sh --background` for a background
diagnostic. An optional trial count follows the flag. This mode requests a
non-activating folder open, scrolls through the fixture's Accessibility
scrollbar and fails the trial if it detects the fixture app in the foreground.
It uses the same CSV format. Use the default mode for foreground acceptance.

After all trials complete, the benchmark exits with status 2 if any trial
reaches or exceeds 1.5 seconds to the accessible window or 1 second to
confirmed scroll. It keeps every CSV row on stdout and reports the missed
targets and trials on stderr. An incomplete probe exits with status 1.

The probe attempts to restore the original foreground app if the benchmark
app still has focus when a trial ends. The script removes its processes,
temporary Launch Services registration, fixture preferences and files when
it exits. The benchmark bundle uses a unique identifier with Finder Services
and URL scheme registrations removed.

#### Local foreground acceptance

On 2026-12-24, `bash tests/benchmark_native_listing.sh 7` passed on an
Apple M4 Mac mini (Mac16,10) with 24 GiB RAM, macOS 27.3.1 (26C91) and an
internal APFS SSD. The optimized benchmark bundle was built from
`b192d2b12dc4e124188667d19ef5b4b8062ecc29` with Xcode 27.0 and Rust 1.98.0.
Each trial launched a fresh process with an isolated home and opened the same
newly created, cache-warm directory of 100,000 empty regular files. Trial 1
was the first launch of the new bundle. OS caches stayed in place. The probe
confirmed a different visible filename after scrolling and verified all
100,000 rows every time.

| Trial | First accessible window | First visible file | Scroll confirmed | All 100,000 rows |
| --- | ---: | ---: | ---: | ---: |
| 1 | 0.808348 s | 0.869393 s | 0.878592 s | 1.050698 s |
| 2 | 0.541401 s | 0.574233 s | 0.584003 s | 0.794874 s |
| 3 | 0.506483 s | 0.534920 s | 0.544520 s | 0.728316 s |
| 4 | 0.526372 s | 0.563561 s | 0.571811 s | 0.752134 s |
| 5 | 0.475512 s | 0.513016 s | 0.521783 s | 0.695489 s |
| 6 | 0.462742 s | 0.489244 s | 0.497144 s | 0.679457 s |
| 7 | 0.479957 s | 0.510215 s | 0.520172 s | 0.703924 s |

All seven launches exposed an accessible window in under 1.5 seconds and
confirmed a scroll in under 1 second. The first launch confirmed a scroll in
0.879 seconds. [Tracking issue #10](https://github.com/OmniMCP-AI/pairfinder/issues/10)

#### Earlier measurements

The earlier probe accepted a different folder with the same filenames and row
count in a hosted diagnostic. The exact-fixture check rejected that folder
before moving the scrollbar. Given a symlink to the fixture, the foreground
diagnostic verified the resolved folder, scrolling and all 100,000 rows in one
window. The archived folder-open timings below predate this change.
[Hosted folder identity diagnostic](https://github.com/OmniMCP-AI/pairfinder/actions/runs/50951906264/job/157293103798)

The stock optimized bundle at `27331bf` ran on hosted macOS 26.7.3 on a
virtual Apple M1 with three vCPUs, 7 GiB of RAM and local APFS. With a
cache-warm 100,000-entry folder, seven fresh processes opened the exact
folder, moved to a different visible filename on scroll and exposed all
100,000 rows. First use took 3.789 seconds to the accessible window and
4.090 seconds to confirmed scroll. One trial met the 1.5-second window
target. All seven exceeded one second to first scroll.
[Stock hosted benchmark](https://github.com/OmniMCP-AI/pairfinder/actions/runs/50813854928/job/156818633199)

A separate instrumented build on the same hosted macOS version measured
2.289 seconds from Swift entry to window attachment on first use, compared
with 0.828–1.047 seconds on repeats. Attachment to the first accessibility
observation of the window took 1.098–1.685 seconds. The instrumentation and
accessibility observation affect timing. The stock run remains the
acceptance measurement at that revision.
[Hosted startup phase diagnostic](https://github.com/OmniMCP-AI/pairfinder/actions/runs/50818805995/job/156835673889)

On 2026-12-21, commit `de608c2bf74a4d8ca2ceed8301ffdb99aaf85a3d` ran with
the isolated benchmark bundle on an Apple M4 Mac mini with 24 GiB RAM, macOS
27.2.1 (26B131) and an internal APFS SSD. Each launch used a fresh app process
and the same newly created, cache-warm folder of 100,000 empty files. The
optimized build finished with a debug-info stripping warning because
`rust-objcopy` could not load `libLLVM`.

| Trial | First accessible window | First visible file | Scroll confirmed | All 100,000 rows |
| --- | ---: | ---: | ---: | ---: |
| 1 | 1.009442 s | 1.117986 s | 1.128493 s | 1.249507 s |
| 2 | 0.528740 s | 0.571037 s | 0.578406 s | 0.704027 s |
| 3 | 0.555765 s | 0.596784 s | 0.605681 s | 0.830202 s |
| 4 | 0.540464 s | 0.585496 s | 0.592843 s | 0.714295 s |
| 5 | 0.525754 s | 0.650216 s | 0.657960 s | 0.777558 s |
| 6 | 0.535372 s | 0.579809 s | 0.589825 s | 0.708396 s |
| 7 | 0.525606 s | 0.624587 s | 0.632324 s | 0.887993 s |

All seven trials met the 1.5-second launch target. Six met the one-second
scroll target. The first window became accessible at 1.009442 s and scrolling
was confirmed 119.051 ms later. The first-launch scroll miss remains open in
[#10](https://github.com/OmniMCP-AI/pairfinder/issues/10).

The probe reported all seven trials. The wrapper exited with status 1 during
teardown because `defaults read` found the generated domain while
`defaults delete` reported it absent. The generated normal preferences file
was verified to contain an empty dictionary and removed manually. The temporary
Launch Services registration, processes and trial files were verified removed.

On 2026-12-21, commit `135562e4ebd20bafba3e69c8222608527aca1e51` was
measured on an Apple M4 Mac mini with 24 GiB RAM, macOS 27.2.1 (26B131),
Swift 6.4, Rust 1.98.0 and an internal APFS SSD. The fixture was newly
created and cache-warm. No caches were cleared. The release build finished
with a Rust debug-info stripping warning. The measurements below used the
standard bundle identifier before the benchmark bundle was isolated.

| Trial | First accessible window | First visible file | Scroll confirmed | All 100,000 rows |
| --- | ---: | ---: | ---: | ---: |
| 1 | 1.138 s | 1.176 s | 1.186 s | 2.021 s |
| 2 | 0.715 s | 0.770 s | 0.779 s | 0.878 s |
| 3 | 0.678 s | 0.716 s | 0.726 s | 0.845 s |
| 4 | 0.544 s | 0.705 s | 0.714 s | 1.182 s |
| 5 | 0.580 s | 0.621 s | 0.630 s | 0.741 s |
| 6 | 0.560 s | 0.605 s | 0.612 s | 1.103 s |
| 7 | 0.652 s | 0.687 s | 0.697 s | 1.154 s |

All seven trials met the 1.5-second launch target. Six met the one-second
scroll target. On the first run the window itself appeared after one
second, and scrolling followed 48 ms later. A second release build and
fresh fixture reproduced that pattern. Its first window appeared at 1.085 s,
and scrolling followed at 1.126 s. The other six trials scrolled at
0.658–0.720 s. With the now-warm binary at three fresh app paths, first
opens scrolled at 0.859–0.916 s, and the next cold process at each path
scrolled at 0.659–0.671 s. Two further diagnostic runs with macOS `sample`
showed the main thread in SwiftUI and AppKit initial window construction
during startup. The first-launch scroll miss remains open in #10.

On 2026-12-21, commit `5237565bad5b2a95be3701980e445f6cad075912` ran on an
Apple M4 Mac mini with 24 GiB RAM, macOS 27.2.1 (26B131), Swift 6.4, and an
internal APFS SSD. The release build used Rust 1.98.0 and supplied its bundled
LLVM library path to Cargo so debug-info stripping completed. Seven fresh app
processes with separate temporary homes opened the same newly populated,
cache-warm directory of 100,000 empty files. System caches were left intact.

| Trials | First accessible window | First visible file | Scroll confirmed | All 100,000 rows |
| --- | ---: | ---: | ---: | ---: |
| 1 | 1.321008 s | 1.384109 s | 1.394829 s | 1.813319 s |
| 2–7 | 0.552920–0.672076 s | 0.609079–0.714129 s | 0.617118–0.722584 s | 0.723309–0.982729 s |

All seven trials met the 1.5-second launch target. Six met the one-second
scroll target. The first launch confirmed scrolling 73.821 ms after the
window became accessible. The first-launch scroll target remains open in
[#10](https://github.com/OmniMCP-AI/pairfinder/issues/10).

The wrapper exited with status 1 during teardown when the fixture's empty
preference plist remained on disk. The plist was removed manually. The fixture
preferences, Launch Services registration, files, and processes were verified
absent. A headless check reproduced the leftover plist after a successful
`defaults delete`. The wrapper now checks for an empty plist after the delete
attempt.

### Native browser toolbar

The browser window now uses AppKit toolbar items for its existing actions,
menus and overflow. Each window owns its action targets and enabled state.
The browser panes and their sheets remain SwiftUI views with native tables.

On hosted Apple Silicon macOS 26.7.3, the stock `7323632` app and the native
toolbar at `ae2239a` used Xcode 26.6, Swift 6.3.3 and 28 byte-identical
non-main bundle files. Eight alternating launch pairs used the same
cache-warm APFS directory of 100,000 files. Each launch used a fresh process
and home. The stock app launched first. It confirmed scroll at 3.848 seconds,
followed by the native-toolbar app at 1.199 seconds on the same VM. The
later seven pairs provide a separate comparison from the first observed pair.

| Endpoint | Native toolbar minus stock, median paired change | Native toolbar sooner |
| --- | ---: | ---: |
| Accessible window | −203 ms | 7/7 |
| First visible file | −241 ms | 6/7 |
| Confirmed scroll | −238 ms | 7/7 |
| Toolbar affordances | −245 ms | 7/7 |
| All 100,000 rows | −254 ms | 5/7 |

All 18 actions matched in availability, enabled state and placement at the
900- and 700-point widths. The VM clamped the requested wider window, so
the wider check remains open. The native toolbar met the 1.5-second
accessible-window target in eight of eight runs, compared with seven of eight
for stock. All 16 timed launches exceeded one second to confirmed scroll.
[Hosted native toolbar benchmark](https://github.com/OmniMCP-AI/pairfinder/actions/runs/50887143751/job/157073627295)
· [First-scroll target](https://github.com/OmniMCP-AI/pairfinder/issues/10)

### Pane publication and main-queue work

On December 21, the listing worker moved filename decoding off the main queue.
The pane publishes its first row as soon as it arrives and publishes again when
at least 64 rows are available. Later publications are coalesced at 150 ms.

Five paired headless trials ran the optimized pane model before and after the
change on an Apple M4 Mac mini with 24 GiB RAM, macOS 27.2.1 (26B131) and an
internal APFS SSD. Each trial used a fresh process, the same optimized
`pairfinder-list` executable and the same cache-warm directory of 100,000
newly created empty files. The order alternated within each pair, with the baseline
running first overall. Completion includes the final filename sort. The callback
total measures main-queue time inside the per-batch stream callbacks.

| Trial | First 64 before | First 64 after | Complete before | Complete after | Main callbacks before | Main callbacks after |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 455.0 ms | 10.7 ms | 1.106 s | 0.660 s | 71.3 ms | 8.0 ms |
| 2 | 6.1 ms | 7.6 ms | 0.731 s | 0.693 s | 77.4 ms | 7.4 ms |
| 3 | 11.6 ms | 7.0 ms | 0.743 s | 0.818 s | 74.1 ms | 8.2 ms |
| 4 | 7.5 ms | 7.7 ms | 0.825 s | 0.868 s | 74.7 ms | 6.9 ms |
| 5 | 704.2 ms | 5.7 ms | 0.707 s | 0.839 s | 73.0 ms | 8.1 ms |

The longest gaps in a 16 ms main-queue timer ranged from 18.0 to 20.5 ms
before and 17.4 to 40.4 ms after. These runs measured pane-model publication
and scheduling. Cold launch, visible rows and keyboard control require the
native window probes.

The pane still publishes at one and 64 rows. If those rows fit in the native
viewport, it also publishes as soon as enough rows arrive to scroll. The
threshold uses the viewport height, row height and spacing between rows.

Seven alternating pairs of fresh processes hosted the native browser offscreen
in a debug build on an Apple M4 Mac mini running macOS 27.3.1. At Max density,
the 1,555-point viewport could fit the adapter's first 64 rows. After the
adapter released 32 more rows, median time to confirmed scrolling fell from
179.0 ms to 26.7 ms. Both versions displayed all 100,000 rows in every run.
The foreground cold first-scroll target remains open.

### Stalled SMB check

On the same Mac, the left pane browsed a real read-only SMB2 share mounted
over loopback. The right pane showed 2,048 local fixture files. The probe
suspended the owned SMB server, refreshed the left pane with metadata caching
disabled, then waited 150 ms before pressing Tab. It confirmed focus in the
right pane 235 ms after the refresh request. Moving the right scrollbar showed
a different local filename after 270 ms. The SMB server was still suspended
at both checkpoints. The test resumed the server, unmounted the share, and
removed the owned app and fixture. Reconnect behavior on a production share
remains to be checked.

## Exact duplicates benchmark

With Rust 1.98.0 active, use these commands from the repository root to build
the optimized scanner and run the fixture.

```sh
cargo build --release --bin pairfinder-duplicates
python3 tests/benchmark_duplicates.py target/release/pairfinder-duplicates
```

The scanner took **7.204 seconds** in the initial run and **5.248 seconds**
after integration on an Apple M4 with 24 GiB RAM, macOS 27.2.1 (26B131),
local APFS SSD storage and a Rust 1.98.0 release build. The fixture creates
100,000 files of 4,096 bytes across 100 subfolders and checks for 100 exact
pairs and 100 same-sample decoys. Timing begins with the just-created fixture
in a warm filesystem cache and includes process startup and JSON serialization.

## Initial spike evidence and provisional choice

The earlier synthetic-list spike displayed 100,000 generated names in each pane
and a collapsible synthetic preview; the current shell replaces that experiment.
On an Apple M4 with 24 GiB RAM, macOS 27.2.1 (26B131), Swift 6.4, the
optimized spike source compiled with `swiftc`. One unattended launch reported the
first row's `onAppear` at **1.044 s after app initialization**. The process was
stopped after eight seconds. This single observation is not a benchmark of cold
launch, first usable frame, scrolling, actual disk listings or the release
targets. The log contained two `NSTableView` delegate reentrancy warnings;
their cause and impact remain uninvestigated. `swift build -c release` did not
finish in the initial attempt and was stopped; the direct compiler build completed.

SwiftUI is the provisional first choice for this macOS-only spike: it keeps
the shell small and gives access to AppKit where necessary. The spike has not
demonstrated sufficient behavior to make the decision final. Apple SDK and
toolchain terms apply. The Rust text diff uses the `similar` crate. No legal
conclusion is implied. iced, Slint and custom rendering were not benchmarked;
evaluate them if native list behavior, performance, or future platform needs
cannot be met. Their licensing and distribution implications would need review.

## Remaining acceptance checks

The macOS client-handoff fixture confirmed the proposed customer layout,
draft refinement, cancellation and stale-input refusal through the shipped
adapter. A separate Undo invocation restored the approved draft and preserved
a later edit to a moved file.

On macOS 27.2.1, a packaged build at `6262e0b` aborted in Quick Look when Space
closed a preview after rapid row changes. The build at `b9decba` passed the
same keyboard sequence twice. Quick Look rendered the text, PNG, PDF page and
MP4 frame. The two-second video showed 320 × 180 dimensions, the WAV showed a
one-second duration, and the unrecognized file showed size, modification time
and an unavailable message. A six-arrow burst through a 256 MiB sparse text
fixture ended on the PNG, which stayed visible. Space restored the pane widths
from 339 and 339 points to their original 450 and 449 points. The second run
completed eight close cycles, and both runs preserved all fixture bytes.
The preview-worker tests separately cover stalled lookups and stale results.

- Repeat cold folder-open tests against the timing targets. Measure both
  100,000-entry panes in use together and check failure, retry, and reconnect
  against a production SMB share. The benchmark records the local and
  loopback results.
- Verify VoiceOver navigation and other Quick Look providers.
  The native hidden-window fixture verified the primary frame and divider
  after reopening in the same process and after relaunch. A second open window
  kept its own layout. The cold and warm desktop fixture verified independent
  folder windows and the order of a two-folder comparison.
- The `Checks/Finder` fixture uses a private native pasteboard and AppKit drag
  URL representations. It verifies conflict handling, rejected input, and
  journaled Undo. Live drag fixtures covered Finder in both directions, folder
  drops, a separate native attachment field, Option-copy, and Command-move
  between PairFinder panes.
- Repeat the live model handoff with other locally configured models. Stale
  input, interrupted apply, and undo that preserves later edits are covered
  by the deterministic adapter fixtures.

The release evidence is tracked in [issue #5](https://github.com/OmniMCP-AI/pairfinder/issues/5).
