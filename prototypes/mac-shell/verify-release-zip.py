#!/usr/bin/env python3
"""Audit a locally produced PairFinder distribution ZIP on macOS 14 or later."""

import argparse
import filecmp
import hashlib
import os
from pathlib import Path
import plistlib
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import zipfile


APP = "PairFinder.app"
BUNDLE_ID = "ai.omnimcp.pairfinder"
MAIN = "Contents/MacOS/PairFinder"
HELPERS = "Contents/Helpers/"
DRIVE = HELPERS + "pairfinder-drive-create"
# Locked default Cargo build (`--bins`), including its default feature-gated helpers.
RUST_HELPERS = {
    HELPERS + "pairfinder-" + name for name in (
        "archive", "cleaning", "cloud", "compare", "convert", "diff", "disk-usage",
        "duplicates", "fileops", "list", "purpose", "query", "recovery", "revisions",
        "sftp", "space", "wiki", "zip",
    )
}
GO = "Contents/Resources/Go-Drive-Create/"
SIGNING_FILES = {"Contents/_CodeSignature/CodeResources", "Contents/CodeResources"}
RUST = "Contents/Resources/Rust-Standard-Library/"
SHELL_ROOT = Path(__file__).resolve().parent
COMPILER_RT_CHECKSUMS = SHELL_ROOT / "LLVM-COMPILER-RT.sha256"
COMPILER_RT_LICENSE = "Contents/Resources/LLVM-Compiler-RT/LICENSE.TXT"
SOURCE_NOTICES = {
    "Contents/Resources/LICENSE": SHELL_ROOT.parents[1] / "LICENSE",
    "Contents/Resources/CARGO-THIRD-PARTY-NOTICES.txt": SHELL_ROOT / "CARGO-THIRD-PARTY-NOTICES.txt",
}
RUST_NOTICES = {
    **{RUST + name: "share/doc/rust/" + name for name in (
        "COPYRIGHT-library.html",
        "licenses/Apache-2.0.txt",
        "licenses/BSD-2-Clause.txt",
        "licenses/LLVM-exception.txt",
        "licenses/MIT.txt",
        "licenses/Unicode-3.0.txt",
    )},
    **{RUST + name: "lib/rustlib/src/rust/library/" + name for name in (
        "compiler-builtins/LICENSE.txt",
        "compiler-builtins/libm/LICENSE.txt",
    )},
}
NOTICES = {
    *SOURCE_NOTICES,
    COMPILER_RT_LICENSE,
    *RUST_NOTICES,
}


def validate_zip(archive):
    # ditto preserves macOS metadata. Reject links and ambiguous paths before
    # handing it the private copy of this locally produced ZIP.
    seen = set()
    with zipfile.ZipFile(archive) as bundle:
        for entry in bundle.infolist():
            name = entry.orig_filename
            parts = name.removesuffix("/").split("/")
            mode = stat.S_IFMT(entry.external_attr >> 16)
            file_type = stat.S_IFDIR if entry.is_dir() else stat.S_IFREG
            key = name.removesuffix("/").casefold()
            if (
                not re.fullmatch(r"[A-Za-z0-9_!@+./-]+", name)
                or any(part in ("", ".", "..") for part in parts)
                or parts[0] not in (APP, "__MACOSX")
                or mode not in (0, file_type)
                or key in seen
            ):
                raise ValueError(f"Unsafe ZIP entry {name!r}")
            if parts[0] == "__MACOSX" and not entry.is_dir():
                if len(parts) < 2 or not parts[-1].startswith("._"):
                    raise ValueError(f"Unexpected ZIP metadata entry {name!r}")
                target = "/".join(parts[1:-1] + [parts[-1][2:]])
                if target != APP and not target.startswith(APP + "/"):
                    raise ValueError(f"Unexpected ZIP metadata target {target!r}")
            seen.add(key)
            # Also check that the local header names the same entry.
            with bundle.open(entry):
                pass


def bundle_files(root):
    if root.is_symlink() or not root.is_dir() or root.name != APP:
        raise ValueError(f"Expected a {APP} directory at {root}")
    files = {}
    for path in root.rglob("*"):
        mode = path.lstat().st_mode
        if stat.S_ISREG(mode):
            files[path.relative_to(root).as_posix()] = stat.S_IMODE(mode)
        elif not stat.S_ISDIR(mode):
            raise ValueError(f"Unexpected bundle entry {path.relative_to(root)}")
    return files


def verify_drive_notices(candidate, packaged):
    shell_root = Path(__file__).resolve().parent
    connector = shell_root.parents[1] / "connectors/drive-create"
    with tempfile.TemporaryDirectory(prefix="pairfinder-drive-notice-audit-") as directory:
        scratch = Path(directory)
        source = scratch / "drive-create"
        # Go can update go.sum during module verification.
        shutil.copytree(connector, source)
        output = scratch / "notices"
        env = dict(os.environ, GOTOOLCHAIN="local", GOWORK="off", GOFLAGS="", CGO_ENABLED="0",
                   GOOS="darwin", GOARCH="arm64", GOPROXY="off", GONOPROXY="none", GOSUMDB="off")
        try:
            run_check("/bin/bash", str(shell_root / "copy-drive-create-notices.sh"),
                      str((candidate / DRIVE).resolve()), str(output), str(scratch), cwd=source, env=env)
        except ValueError as error:
            raise ValueError("Drive notice regeneration failed. Use the release build's Go toolchain "
                             f"and cached module sources.\n{error}") from error

        regenerated = {GO + path.relative_to(output).as_posix(): path
                       for path in output.rglob("*") if path.is_file()}
        missing = regenerated.keys() - packaged
        extra = packaged - regenerated.keys()
        if missing or extra:
            raise ValueError(f"Drive notice inventory differs from the regenerated inventory. "
                             f"Missing {sorted(missing)}. Extra {sorted(extra)}.")
        for name, path in sorted(regenerated.items()):
            if path.read_bytes() != (candidate / name).read_bytes():
                raise ValueError(f"Drive notice differs from the regenerated file: {name}")


def verify_compiler_rt_notice(candidate, app):
    checksums = COMPILER_RT_CHECKSUMS.read_text(encoding="ascii")
    pins = re.findall(r"^([0-9a-f]{64})  LICENSE\.TXT$", checksums, re.MULTILINE)
    if len(pins) != 1:
        raise ValueError(f"Expected one LICENSE.TXT SHA-256 pin in {COMPILER_RT_CHECKSUMS}")
    for bundle, label in ((candidate, "Candidate"), (app, "ZIP")):
        if hashlib.sha256((bundle / COMPILER_RT_LICENSE).read_bytes()).hexdigest() != pins[0]:
            raise ValueError(f"{label} notice differs from the pinned SHA-256: {COMPILER_RT_LICENSE}")


def verify_rust_notices(candidate, app, rust_sysroot):
    try:
        available = rust_sysroot.is_dir()
    except OSError:
        available = False
    if not available:
        raise ValueError(f"Rust build sysroot is unavailable at {rust_sysroot}. "
                         "Pass the retained release build sysroot with --rust-sysroot.")
    for name, relative in RUST_NOTICES.items():
        source = rust_sysroot / relative
        component = ("standard-library documentation and licenses" if relative.startswith("share/")
                     else "matching rust-src component")
        message = f"Expected a readable, nonempty Rust notice at {source}. Check the build toolchain's {component}."
        try:
            canonical = source.read_bytes() if source.is_file() else b""
        except OSError as error:
            raise ValueError(message) from error
        if not canonical:
            raise ValueError(message)
        for bundle, label in ((candidate, "Candidate"), (app, "ZIP")):
            if (bundle / name).read_bytes() != canonical:
                raise ValueError(f"{label} notice differs from the Rust build sysroot: {name}")


def verify_payload(candidate, app, rust_sysroot):
    expected = bundle_files(candidate)
    if expected.keys() & SIGNING_FILES:
        raise ValueError("Use the pre-signing release candidate as the reference")
    has_drive = DRIVE in expected
    helpers = RUST_HELPERS | ({DRIVE} if has_drive else set())

    go_notices = {name for name in expected if name.startswith(GO)}
    if has_drive:
        verify_drive_notices(candidate, go_notices)
    elif go_notices:
        raise ValueError("Go notices are present without the Drive helper")

    notices = NOTICES | go_notices
    executables = helpers | {MAIN}
    required = notices | executables | {
        "Contents/Info.plist", "Contents/Resources/PairFinder.icns",
    }
    missing = required - expected.keys()
    extra = expected.keys() - required
    if missing or extra:
        raise ValueError(f"Unexpected candidate file inventory. Missing {sorted(missing)}. Extra {sorted(extra)}.")
    for name in sorted(required):
        if not (candidate / name).stat().st_size:
            raise ValueError(f"Empty candidate file {name}")

    actual = bundle_files(app)
    missing = expected.keys() - actual.keys()
    extra = actual.keys() - expected.keys() - SIGNING_FILES
    if missing or extra:
        raise ValueError(f"Bundle file inventory differs. Missing {sorted(missing)}. Extra {sorted(extra)}.")
    if {name for name, mode in actual.items() if mode & 0o111} != executables:
        raise ValueError("ZIP executable inventory differs from the release candidate")
    verify_compiler_rt_notice(candidate, app)
    verify_rust_notices(candidate, app, rust_sysroot)
    for name, mode in sorted(expected.items()):
        if (mode & 0o111) != (actual[name] & 0o111):
            raise ValueError(f"Executable permissions differ for {name}")
        if name in SOURCE_NOTICES:
            canonical = SOURCE_NOTICES[name].read_bytes()
            for bundle, label in ((candidate, "Candidate"), (app, "ZIP")):
                if (bundle / name).read_bytes() != canonical:
                    raise ValueError(f"{label} notice differs from the release source: {name}")
        elif name not in executables and (candidate / name).read_bytes() != (app / name).read_bytes():
            raise ValueError(f"File differs from the release candidate: {name}")
    return sorted(helpers), len(notices), len(expected) - len(executables)


def file_version(metadata):
    # Reading a file can update its access time.
    return (metadata.st_dev, metadata.st_ino, metadata.st_mode, metadata.st_size,
            metadata.st_mtime_ns, metadata.st_ctime_ns)


def verify_signed_reference(signed_reference, app):
    expected = bundle_files(signed_reference)
    actual = bundle_files(app)
    missing = expected.keys() - actual.keys()
    extra = actual.keys() - expected.keys()
    if missing or extra:
        raise ValueError(f"Bundle file inventory differs from the signed reference. "
                         f"Missing {sorted(missing)}. Extra {sorted(extra)}.")
    for name, mode in sorted(expected.items()):
        reference = signed_reference / name
        extracted = app / name
        with reference.open("rb") as original, extracted.open("rb") as archived:
            original_state = os.fstat(original.fileno())
            archived_state = os.fstat(archived.fileno())
            if stat.S_IMODE(original_state.st_mode) != mode or stat.S_IMODE(archived_state.st_mode) != mode:
                raise ValueError(f"Permissions differ from the signed reference: {name}")
            while True:
                block = original.read(1024 * 1024)
                if block != archived.read(1024 * 1024):
                    raise ValueError(f"File differs from the signed reference: {name}")
                if not block:
                    break
            if (file_version(original_state) != file_version(reference.lstat())
                    or file_version(archived_state) != file_version(extracted.lstat())):
                raise ValueError(f"File changed during the signed-reference comparison: {name}")
    return len(expected)


def run_check(*command, cwd=None, env=None):
    result = subprocess.run(command, cwd=cwd, env=env,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    if result.returncode:
        raise ValueError(f"{Path(command[0]).name} failed for {command[-1]}\n{result.stdout.rstrip()}")
    return result.stdout


def verify_executable_payload(candidate, app, helpers):
    # Apple signing aligns the Go linker's __LINKEDIT segment. Apply the same
    # signing settings to both copies before removing their signatures.
    sign = ("/usr/bin/codesign", "--force", "--sign", "-", "--timestamp=none",
            "--identifier", BUNDLE_ID + ".audit.normalized", "--options", "runtime")
    for name in (MAIN, *helpers):
        with tempfile.TemporaryDirectory(prefix="pairfinder-executable-audit-") as directory:
            staging = Path(directory)
            basename = Path(name).name
            original = staging / f"candidate-{basename}"
            archived = staging / f"extracted-{basename}"
            for bundle, copy in ((candidate, original), (app, archived)):
                shutil.copyfile(bundle / name, copy)
                run_check(*sign, str(copy))
                run_check("/usr/bin/codesign", "--remove-signature", str(copy))
            if not filecmp.cmp(original, archived, shallow=False):
                raise ValueError(f"Executable differs from the pre-signing candidate: {name}")


def version_parts(value, label):
    if not isinstance(value, str) or not re.fullmatch(r"[1-9][0-9]{0,4}(?:\.[0-9]{1,3}){0,2}", value):
        raise ValueError(f"Invalid macOS version for {label}: {value!r}")
    parts = tuple(int(part) for part in value.split("."))
    return parts + (0,) * (3 - len(parts))


def verify_deployment_targets(app, helpers, advertised):
    supported = version_parts(advertised, "Info.plist LSMinimumSystemVersion")
    for name in (MAIN, *helpers):
        executable = str(app / name)
        if run_check("/usr/bin/xcrun", "lipo", "-archs", executable).split() != ["arm64"]:
            raise ValueError(f"{name} must have exactly one arm64 architecture")

        report = run_check("/usr/bin/xcrun", "vtool", "-show-build", executable)
        fields = {}
        for key, value in re.findall(r"^[ \t]*(cmd|platform|minos|version)[ \t]+(\S+)[ \t]*$", report, re.MULTILINE):
            fields.setdefault(key, []).append(value)
        if fields.get("cmd") == ["LC_BUILD_VERSION"] and fields.get("platform") == ["MACOS"]:
            minimum = fields.get("minos", [])
        elif fields.get("cmd") == ["LC_VERSION_MIN_MACOSX"]:
            minimum = fields.get("version", [])
        else:
            minimum = []
        if len(minimum) != 1:
            raise ValueError(f"{name} must declare one macOS deployment target")
        if version_parts(minimum[0], name) > supported:
            raise ValueError(f"{name} requires macOS {minimum[0]}, newer than the advertised macOS {advertised}")


def verify_dynamic_dependencies(app, helpers):
    system_roots = ("/System/Library/", "/usr/lib/")
    dependency_row = re.compile(
        r"\t(.+) \(compatibility version [0-9]+\.[0-9]+\.[0-9]+, "
        r"current version [0-9]+\.[0-9]+\.[0-9]+(?:, [a-z -]+)*\)"
    )
    dylib_command = re.compile(
        r"^[ \t]+cmd (?:LC_LOAD_DYLIB|LC_LOAD_WEAK_DYLIB|LC_REEXPORT_DYLIB|"
        r"LC_LAZY_LOAD_DYLIB|LC_LOAD_UPWARD_DYLIB|LC_PREBOUND_DYLIB)$", re.MULTILINE
    )
    dependencies = set()
    for name in (MAIN, *helpers):
        executable = str(app / name)
        report = run_check("/usr/bin/xcrun", "otool", "-L", executable).splitlines()
        if not report or report[0] != executable + ":":
            raise ValueError(f"Unexpected otool -L header for {name}")
        # otool prints install names verbatim, including any embedded line breaks.
        commands = run_check("/usr/bin/xcrun", "otool", "-l", executable)
        if len(report) - 1 != len(dylib_command.findall(commands)):
            raise ValueError(f"Ambiguous otool dependency inventory for {name}")
        for line in report[1:]:
            row = dependency_row.fullmatch(line)
            if row is None:
                raise ValueError(f"Unexpected otool -L dependency row for {name}: {line!r}")
            install_name = row[1]
            if (
                not install_name.startswith(system_roots)
                or not re.fullmatch(r"(?:/[A-Za-z0-9_.+-]+)+", install_name)
                or {".", ".."}.intersection(install_name.split("/"))
            ):
                raise ValueError(f"{name} has a non-system dynamic dependency: {install_name!r}")
            dependencies.add(install_name)
    return sorted(dependencies)


def verify_signatures(app, helpers, team):
    # Apple TN3127's Developer ID Application requirement, restricted to this team.
    developer_id = (
        "anchor apple generic "
        "and certificate 1[field.1.2.840.113635.100.6.2.6] exists "
        "and certificate leaf[field.1.2.840.113635.100.6.1.13] exists "
        f'and certificate leaf[subject.OU] = "{team}"'
    )
    verify = ("/usr/bin/codesign", "--verify", "--strict", "--all-architectures")
    run_check(*verify, "--deep", str(app))
    run_check(*verify, "-R", f'={developer_id} and identifier "{BUNDLE_ID}"', str(app))
    for name in helpers:
        run_check(*verify, "-R", f"={developer_id}", str(app / name))


def audit(archive, candidate, team, signed_reference=None, *, rust_sysroot):
    with tempfile.TemporaryDirectory(prefix="pairfinder-zip-audit-") as directory:
        staging = Path(directory)
        local_zip = staging / "distribution.zip"
        shutil.copyfile(archive, local_zip)
        validate_zip(local_zip)
        extracted = staging / "extracted"
        extracted.mkdir()
        run_check("/usr/bin/ditto", "-x", "-k", "--rsrc", str(local_zip), str(extracted))
        if {path.name for path in extracted.iterdir()} != {APP}:
            raise ValueError(f"The ZIP must contain a single top-level {APP}")
        app = extracted / APP
        helpers, notice_count, file_count = verify_payload(candidate, app, rust_sysroot)
        print(f"Payload matched {file_count} files byte for byte, including {notice_count} notice files. "
              f"Executable inventory matched the app and {len(helpers)} helpers.", file=sys.stderr)
        source_result = "Matched the PairFinder license and Cargo notices byte for byte against the release source."
        print(source_result, file=sys.stderr)
        compiler_rt_result = "Matched the compiler-rt license in both apps against the pinned SHA-256."
        print(compiler_rt_result, file=sys.stderr)
        rust_result = (f"Matched all {len(RUST_NOTICES)} Rust notices in both apps byte for byte "
                       "against the supplied build sysroot.")
        print(rust_result, file=sys.stderr)
        drive_result = ()
        if DRIVE in helpers:
            drive_result = (
                "Regenerated the Drive helper build info and all Go module and toolchain notices "
                "from the pre-signing helper and matching Go build inputs. All matched byte for byte.",
            )
            print(drive_result[0], file=sys.stderr)
        reference_result = ()
        if signed_reference is not None:
            signed_count = verify_signed_reference(signed_reference, app)
            reference_result = (
                f"Signed reference matched all {signed_count} files byte for byte, including executables "
                "and signature files, with matching file permissions.",
            )
            print(reference_result[0], file=sys.stderr)
        info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
        advertised = info.get("LSMinimumSystemVersion")
        verify_deployment_targets(app, helpers, advertised)
        dependencies = verify_dynamic_dependencies(app, helpers)
        verify_signatures(app, helpers, team)
        verify_executable_payload(candidate, app, helpers)
        run_check("/usr/bin/xcrun", "stapler", "validate", str(app))
        run_check("/usr/bin/syspolicy_check", "distribution", str(app))

        sha256 = hashlib.sha256()
        with local_zip.open("rb") as file:
            for block in iter(lambda: file.read(1024 * 1024), b""):
                sha256.update(block)
        return "\n".join((
            f"Archive {archive.name} ({local_zip.stat().st_size} bytes)",
            f"SHA-256 {sha256.hexdigest()}",
            f"{BUNDLE_ID} {info['CFBundleShortVersionString']} (build {info['CFBundleVersion']})",
            f"Matched {notice_count} notice files and {file_count - notice_count} other resources "
            "byte for byte against the pre-signing candidate.",
            source_result,
            compiler_rt_result,
            rust_result,
            *drive_result,
            f"Matched the app executable and all {len(helpers)} helpers byte for byte against the "
            "pre-signing candidate after local ad hoc signing and signature removal on private copies.",
            *reference_result,
            f"All {len(helpers) + 1} executables declare arm64 macOS deployment targets "
            f"at or below the bundle's advertised macOS {advertised}.",
            f"Found {len(dependencies)} unique direct system dynamic dependencies in "
            f"{len(helpers) + 1} executables.",
            *(f"  {dependency}" for dependency in dependencies),
            f"Verified strict signatures for Developer ID team {team}, the stapled Apple ticket "
            "and macOS distribution policy.",
        ))


def interrupted(signum, _frame):
    raise SystemExit(128 + signum)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path, help="Final ditto ZIP containing the stapled app")
    parser.add_argument("candidate", type=Path, help="Retained pre-signing PairFinder.app")
    parser.add_argument("team", help="Expected Apple Developer ID Team ID")
    parser.add_argument("--rust-sysroot", required=True, type=Path, metavar="PATH",
                        help="Retained Rust sysroot from the release build with its matching notice sources")
    parser.add_argument("--signed-reference", type=Path, help="Retained stapled PairFinder.app used to create the ZIP")
    args = parser.parse_args()
    if sys.platform != "darwin" or not Path("/usr/bin/syspolicy_check").is_file():
        parser.error("macOS 14 or later with Xcode command-line tools is required")
    if not re.fullmatch(r"[A-Z0-9]{10}", args.team):
        parser.error("Expected a ten-character Apple Developer ID Team ID")
    signal.signal(signal.SIGHUP, interrupted)
    signal.signal(signal.SIGTERM, interrupted)
    try:
        print(audit(args.archive, args.candidate, args.team, args.signed_reference, rust_sysroot=args.rust_sysroot))
    except (KeyError, OSError, ValueError, RuntimeError, zipfile.BadZipFile) as error:
        parser.exit(1, f"Release ZIP verification failed: {error}\n")


if __name__ == "__main__":
    main()
