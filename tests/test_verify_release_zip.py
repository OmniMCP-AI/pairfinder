from importlib.util import module_from_spec, spec_from_file_location
import os
from pathlib import Path
from shutil import copy2, copytree
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch


SCRIPT = Path(__file__).resolve().parents[1] / "prototypes/mac-shell/verify-release-zip.py"
spec = spec_from_file_location("verify_release_zip", SCRIPT)
verifier = module_from_spec(spec)
spec.loader.exec_module(verifier)

RUST_HELPERS = {
    f"Contents/Helpers/pairfinder-{name}"
    for name in (
        "archive", "cleaning", "cloud", "compare", "convert", "diff", "disk-usage",
        "duplicates", "fileops", "list", "purpose", "query", "recovery", "revisions",
        "sftp", "space", "wiki", "zip",
    )
}
COMPILER_RT_LICENSE = "Contents/Resources/LLVM-Compiler-RT/LICENSE.TXT"
RUST_NOTICE_ROOT = "Contents/Resources/Rust-Standard-Library"
RUST_SOURCE_FILES = {
    "COPYRIGHT-library.html": "share/doc/rust/COPYRIGHT-library.html",
    "licenses/Apache-2.0.txt": "share/doc/rust/licenses/Apache-2.0.txt",
    "licenses/BSD-2-Clause.txt": "share/doc/rust/licenses/BSD-2-Clause.txt",
    "licenses/LLVM-exception.txt": "share/doc/rust/licenses/LLVM-exception.txt",
    "licenses/MIT.txt": "share/doc/rust/licenses/MIT.txt",
    "licenses/Unicode-3.0.txt": "share/doc/rust/licenses/Unicode-3.0.txt",
    "compiler-builtins/LICENSE.txt": "lib/rustlib/src/rust/library/compiler-builtins/LICENSE.txt",
    "compiler-builtins/libm/LICENSE.txt": "lib/rustlib/src/rust/library/compiler-builtins/libm/LICENSE.txt",
}
BASE_FILES = """
Contents/Info.plist
Contents/Resources/PairFinder.icns
""".split()
GO_NOTICES = "Contents/Resources/Go-Drive-Create"
MODULE_NOTICE = "modules/example.test/dep@v1.2.3/LICENSE"
BUILD_INFO = (
    "go1.26.0\n"
    "\tdep\texample.test/dep\tv1.2.3\th1:example\n"
    "\tdep\tgoogle.golang.org/api\tv0.1.0\th1:example\n"
)
ATTRIBUTION = "// Copyright 2014 Google Inc.\n// limitations under the License.\n"


def write_file(bundle, name, mode=0o644):
    path = bundle / name
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(name.encode())
    path.chmod(mode)


def write_text(path, content):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8")


class ReleasePayloadTests(unittest.TestCase):
    def setUp(self):
        temporary = TemporaryDirectory(prefix="pairfinder-payload-test-")
        self.addCleanup(temporary.cleanup)
        directory = Path(temporary.name)
        self.candidate = directory / "candidate/PairFinder.app"
        self.extracted = directory / "extracted/PairFinder.app"
        self.rust_sysroot = directory / "release toolchain"
        manifest = directory / "LLVM-COMPILER-RT.sha256"
        write_text(manifest,
                   "0" * 64 + "  os_version_check.c\n"
                   "f00417e9fbe4b6996cf7b1058f7bfcf320e75203953144de34ef3d134ddad70c  LICENSE.TXT\n")
        pinned_checksums = patch.object(verifier, "COMPILER_RT_CHECKSUMS", manifest)
        pinned_checksums.start()
        self.addCleanup(pinned_checksums.stop)
        write_text(self.candidate / COMPILER_RT_LICENSE, "LLVM compiler-rt license fixture\n")
        for name in BASE_FILES:
            write_file(self.candidate, name)
        for name, source in RUST_SOURCE_FILES.items():
            notice = f"Rust toolchain notice fixture: {name}\n"
            write_text(self.rust_sysroot / source, notice)
            write_text(self.candidate / RUST_NOTICE_ROOT / name, notice)
        resources = self.candidate / "Contents/Resources"
        copy2(SCRIPT.parents[2] / "LICENSE", resources)
        copy2(SCRIPT.with_name("CARGO-THIRD-PARTY-NOTICES.txt"), resources)
        for name in RUST_HELPERS | {"Contents/MacOS/PairFinder"}:
            write_file(self.candidate, name, 0o755)

    def copy_to_extracted(self):
        copytree(self.candidate, self.extracted)
        write_file(self.extracted, "Contents/_CodeSignature/CodeResources")

    def add_drive_helper(self):
        # Stub the Go tool at the process boundary and use the actual notice collector.
        fixture = self.candidate.parent / "go-fixture"
        go = fixture / "bin/go"
        write_text(go, """#!/bin/sh
set -eu
case "$1 $2" in
    'env GOROOT') printf '%s\\n' "$TEST_GO_FIXTURE/toolchain" ;;
    'env GOVERSION') printf 'go1.26.0\\n' ;;
    'version -m') printf '%s: ' "$3"; cat "$TEST_GO_FIXTURE/build-info" ;;
    'list -mod=readonly')
        printf 'dep\\tgoogle.golang.org/api\\tv0.1.0\\t%s\\n' "$TEST_GO_FIXTURE/api"
        printf 'dep\\texample.test/dep\\tv1.2.3\\t%s\\n' "$TEST_GO_FIXTURE/dep"
        printf 'std\\tmath\\ttest.go\\n'
        ;;
    'mod verify') test -f go.mod && test -f go.sum ;;
    *) exit 1 ;;
esac
""")
        go.chmod(0o755)
        environment = patch.dict(os.environ, {
            "PATH": str(go.parent) + os.pathsep + os.environ["PATH"],
            "TEST_GO_FIXTURE": str(fixture),
        })
        environment.start()
        self.addCleanup(environment.stop)
        write_text(fixture / "build-info", BUILD_INFO)
        write_text(fixture / "toolchain/src/math/test.go", ATTRIBUTION)

        notice_root = self.candidate / GO_NOTICES
        write_file(self.candidate, "Contents/Helpers/pairfinder-drive-create", 0o755)
        write_text(notice_root / "BUILD-INFO.txt", BUILD_INFO)
        write_text(notice_root / "toolchain/go1.26.0/SOURCE-ATTRIBUTIONS.txt",
                   "src/math/test.go\n" + ATTRIBUTION + "\n")
        for source, notice, content in (
            ("dep/LICENSE", MODULE_NOTICE, "Example module license\n"),
            ("api/LICENSE", "modules/google.golang.org/api@v0.1.0/LICENSE", "Google API license\n"),
            ("api/internal/third_party/uritemplates/LICENSE",
             "modules/google.golang.org/api@v0.1.0/internal/third_party/uritemplates/LICENSE", "Template license\n"),
            ("toolchain/LICENSE", "toolchain/go1.26.0/LICENSE", "Go license\n"),
            ("toolchain/PATENTS", "toolchain/go1.26.0/PATENTS", "Go patents\n"),
        ):
            write_text(fixture / source, content)
            write_text(notice_root / notice, content)

    def test_accepts_the_standard_release_inventory(self):
        self.copy_to_extracted()

        self.assertEqual(
            verifier.verify_payload(self.candidate, self.extracted, self.rust_sysroot),
            (sorted(RUST_HELPERS), 11, 13),
        )

    def test_rejects_the_pairfinder_license_changed_in_both_candidate_and_zip(self):
        write_text(self.candidate / "Contents/Resources/LICENSE", "Different license text\n")
        self.copy_to_extracted()

        with self.assertRaisesRegex(ValueError, "differs from the release source.*Contents/Resources/LICENSE"):
            verifier.verify_payload(self.candidate, self.extracted, self.rust_sysroot)

    def test_rejects_cargo_notices_changed_in_both_candidate_and_zip(self):
        notice = "Contents/Resources/CARGO-THIRD-PARTY-NOTICES.txt"
        write_text(self.candidate / notice, "Different Cargo notices\n")
        self.copy_to_extracted()

        with self.assertRaisesRegex(ValueError, "differs from the release source.*CARGO-THIRD-PARTY-NOTICES"):
            verifier.verify_payload(self.candidate, self.extracted, self.rust_sysroot)

    def test_rejects_the_compiler_rt_license_changed_in_both_candidate_and_zip(self):
        write_text(self.candidate / COMPILER_RT_LICENSE, "Different license text\n")
        self.copy_to_extracted()

        with self.assertRaisesRegex(ValueError, "Candidate notice differs from the pinned SHA-256.*LLVM-Compiler-RT"):
            verifier.verify_payload(self.candidate, self.extracted, self.rust_sysroot)

    def test_rejects_the_compiler_rt_license_changed_only_in_the_zip(self):
        self.copy_to_extracted()
        write_text(self.extracted / COMPILER_RT_LICENSE, "Different license text\n")

        with self.assertRaisesRegex(ValueError, "ZIP notice differs from the pinned SHA-256.*LLVM-Compiler-RT"):
            verifier.verify_payload(self.candidate, self.extracted, self.rust_sysroot)

    def test_rejects_each_rust_notice_changed_in_both_candidate_and_zip(self):
        self.copy_to_extracted()
        for name in RUST_SOURCE_FILES:
            with self.subTest(name=name):
                candidate = self.candidate / RUST_NOTICE_ROOT / name
                packaged = self.extracted / RUST_NOTICE_ROOT / name
                original = candidate.read_bytes()
                write_text(candidate, "Different license text\n")
                write_text(packaged, "Different license text\n")
                try:
                    with self.assertRaises(ValueError) as failure:
                        verifier.verify_payload(self.candidate, self.extracted, self.rust_sysroot)
                    self.assertIn("differs from the Rust build sysroot", str(failure.exception))
                    self.assertIn(f"{RUST_NOTICE_ROOT}/{name}", str(failure.exception))
                finally:
                    candidate.write_bytes(original)
                    packaged.write_bytes(original)

    def test_rejects_a_missing_or_empty_compiler_builtins_source_notice(self):
        self.copy_to_extracted()
        relative = "lib/rustlib/src/rust/library/compiler-builtins/libm/LICENSE.txt"
        source = self.rust_sysroot / relative
        source.unlink()
        for state in ("missing", "empty"):
            with self.subTest(state=state):
                if state == "empty":
                    source.touch()
                with self.assertRaises(ValueError) as failure:
                    verifier.verify_payload(self.candidate, self.extracted, self.rust_sysroot)
                self.assertIn(str(source), str(failure.exception))
                self.assertIn("rust-src", str(failure.exception))

    def test_rejects_an_unavailable_build_sysroot(self):
        self.copy_to_extracted()
        missing = self.rust_sysroot.with_name("unavailable toolchain")

        with self.assertRaises(ValueError) as failure:
            verifier.verify_payload(self.candidate, self.extracted, missing)
        self.assertIn(str(missing), str(failure.exception))
        self.assertIn("--rust-sysroot", str(failure.exception))

    def test_accepts_the_drive_release_inventory_with_module_and_toolchain_notices(self):
        self.add_drive_helper()
        self.copy_to_extracted()

        self.assertEqual(
            verifier.verify_payload(self.candidate, self.extracted, self.rust_sysroot),
            (sorted(RUST_HELPERS | {"Contents/Helpers/pairfinder-drive-create"}), 18, 20),
        )

    def test_rejects_a_module_notice_missing_from_both_candidate_and_zip(self):
        self.add_drive_helper()
        (self.candidate / GO_NOTICES / MODULE_NOTICE).unlink()
        self.copy_to_extracted()

        with self.assertRaisesRegex(ValueError, "Missing.*example.test/dep@v1.2.3/LICENSE"):
            verifier.verify_payload(self.candidate, self.extracted, self.rust_sysroot)

    def test_rejects_a_module_notice_changed_in_both_candidate_and_zip(self):
        self.add_drive_helper()
        write_text(self.candidate / GO_NOTICES / MODULE_NOTICE, "Different license text\n")
        self.copy_to_extracted()

        with self.assertRaisesRegex(ValueError, "differs from the regenerated.*example.test/dep@v1.2.3/LICENSE"):
            verifier.verify_payload(self.candidate, self.extracted, self.rust_sysroot)

    def test_rejects_replacing_an_expected_helper_with_another_well_formed_name(self):
        original = self.candidate / "Contents/Helpers/pairfinder-compare"
        original.rename(original.with_name("pairfinder-other"))
        self.copy_to_extracted()

        with self.assertRaisesRegex(ValueError, "pairfinder-compare.*pairfinder-other"):
            verifier.verify_payload(self.candidate, self.extracted, self.rust_sysroot)

    def test_rejects_unlisted_resource_present_in_both_candidate_and_zip(self):
        write_file(self.candidate, "Contents/Resources/unrelated.txt")
        self.copy_to_extracted()

        with self.assertRaisesRegex(ValueError, "Extra.*unrelated.txt"):
            verifier.verify_payload(self.candidate, self.extracted, self.rust_sysroot)

    def test_rejects_unlisted_file_at_the_root_of_the_go_notices(self):
        self.add_drive_helper()
        write_file(self.candidate, "Contents/Resources/Go-Drive-Create/unrelated.txt")
        self.copy_to_extracted()

        with self.assertRaisesRegex(ValueError, "Extra.*Go-Drive-Create/unrelated.txt"):
            verifier.verify_payload(self.candidate, self.extracted, self.rust_sysroot)


@unittest.skipUnless(sys.platform == "darwin" and Path("/usr/bin/codesign").is_file(), "macOS codesign is required")
class ReleaseExecutablePayloadTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        clang = subprocess.run(["/usr/bin/xcrun", "--sdk", "macosx", "--find", "clang"], capture_output=True)
        if clang.returncode:
            raise unittest.SkipTest("Xcode clang is required")

    def setUp(self):
        temporary = TemporaryDirectory(prefix="pairfinder-executable-test-")
        self.addCleanup(temporary.cleanup)
        directory = Path(temporary.name)
        self.candidate = directory / "candidate/PairFinder.app"
        self.extracted = directory / "extracted/PairFinder.app"
        self.main = "Contents/MacOS/PairFinder"
        original = self.candidate / self.main
        archived = self.extracted / self.main
        self.compile_executable(original, 0)
        archived.parent.mkdir(parents=True)
        copy2(original, archived)
        self.sign_executable(original, "test.pairfinder.candidate")
        self.sign_executable(archived, "test.pairfinder.release")

    def compile_executable(self, path, exit_status):
        path.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run(["/usr/bin/xcrun", "--sdk", "macosx", "clang", "-x", "c", "-", "-o", str(path)],
                       input=f"int main(void) {{ return {exit_status}; }}\n", check=True, text=True)

    def sign_executable(self, path, identifier):
        subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", "--identifier", identifier, str(path)],
                       check=True, capture_output=True)

    def test_accepts_equal_code_with_different_signatures_and_preserves_both_files(self):
        original = self.candidate / self.main
        archived = self.extracted / self.main
        candidate_bytes = original.read_bytes()
        archive_bytes = archived.read_bytes()
        self.assertNotEqual(candidate_bytes, archive_bytes)

        verifier.verify_executable_payload(self.candidate, self.extracted, [])

        self.assertEqual(original.read_bytes(), candidate_bytes)
        self.assertEqual(archived.read_bytes(), archive_bytes)

    def test_rejects_a_signed_helper_with_different_code(self):
        helper = "Contents/Helpers/pairfinder-list"
        original = self.candidate / helper
        archived = self.extracted / helper
        self.compile_executable(original, 0)
        self.compile_executable(archived, 1)
        self.sign_executable(original, "test.pairfinder.list")
        self.sign_executable(archived, "test.pairfinder.list")

        with self.assertRaisesRegex(ValueError, "Executable differs.*Contents/Helpers/pairfinder-list"):
            verifier.verify_executable_payload(self.candidate, self.extracted, [helper])


@unittest.skipUnless(sys.platform == "darwin", "macOS is required")
class ReleaseDynamicDependencyTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        clang = subprocess.run(["/usr/bin/xcrun", "--sdk", "macosx", "--find", "clang"], capture_output=True)
        if clang.returncode:
            raise unittest.SkipTest("Xcode clang is required")

    def setUp(self):
        temporary = TemporaryDirectory(prefix="pairfinder-dependency-test-")
        self.addCleanup(temporary.cleanup)
        self.directory = Path(temporary.name)
        self.app = self.directory / "PairFinder.app"
        self.main = "Contents/MacOS/PairFinder"
        self.helper = "Contents/Helpers/pairfinder-list"
        self.compile(self.app / self.main, "int main(void) { return 0; }")

    def compile(self, output, source, *options):
        output.parent.mkdir(parents=True, exist_ok=True)
        fixture = self.directory / "fixture.c"
        fixture.write_text(source, encoding="utf-8")
        subprocess.run(
            ["/usr/bin/xcrun", "--sdk", "macosx", "clang", "-arch", "arm64", str(fixture),
             *options, "-o", str(output)],
            check=True,
        )

    def link_helper(self, install_name, weak=False):
        library = self.directory / "libPairFinderFixture.dylib"
        self.compile(library, "int pairfinder_fixture(void) { return 42; }",
                     "-dynamiclib", "-Xlinker", "-install_name", "-Xlinker", str(install_name))
        dependency = ("-Xlinker", "-weak_library", "-Xlinker", str(library)) if weak else (str(library),)
        self.compile(self.app / self.helper,
                     "extern int pairfinder_fixture(void); int main(void) { return pairfinder_fixture(); }",
                     *dependency)

    def test_rejects_a_helper_linked_to_an_external_library(self):
        install_name = self.directory / "libPairFinderFixture.dylib"
        self.link_helper(install_name)

        with self.assertRaises(ValueError) as failure:
            verifier.verify_dynamic_dependencies(self.app, [self.helper])
        self.assertIn(self.helper, str(failure.exception))
        self.assertIn(str(install_name), str(failure.exception))

    def test_accepts_and_deduplicates_system_install_names_with_a_runpath(self):
        self.compile(self.app / self.helper,
                     '#include <CoreFoundation/CoreFoundation.h>\n'
                     'int main(void) { return (int)CFStringGetLength(CFSTR("PairFinder")); }',
                     "-framework", "CoreFoundation", "-Xlinker", "-rpath", "-Xlinker", str(self.directory))

        self.assertEqual(
            verifier.verify_dynamic_dependencies(self.app, [self.helper]),
            ["/System/Library/Frameworks/CoreFoundation.framework/Versions/A/CoreFoundation",
             "/usr/lib/libSystem.B.dylib"],
        )

    def test_rejects_nonliteral_and_noncanonical_weak_dependencies(self):
        for install_name in ("@rpath/libPairFinderFixture.dylib", "/usr/lib/../local/lib/libraries.dylib"):
            with self.subTest(install_name=install_name):
                self.link_helper(install_name, weak=True)

                with self.assertRaises(ValueError) as failure:
                    verifier.verify_dynamic_dependencies(self.app, [self.helper])
                self.assertIn(self.helper, str(failure.exception))
                self.assertIn(install_name, str(failure.exception))

    def test_rejects_an_install_name_with_an_embedded_dependency_row(self):
        self.link_helper("/usr/lib/fake.dylib (compatibility version 1.0.0, current version 1.0.0)\n"
                         "\t/usr/lib/alsofake.dylib")

        with self.assertRaisesRegex(ValueError, f"Ambiguous otool dependency inventory for {self.helper}"):
            verifier.verify_dynamic_dependencies(self.app, [self.helper])


if __name__ == "__main__":
    unittest.main()
