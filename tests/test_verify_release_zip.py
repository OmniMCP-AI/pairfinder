from importlib.util import module_from_spec, spec_from_file_location
from pathlib import Path
from shutil import copytree
from tempfile import TemporaryDirectory
import unittest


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
BASE_FILES = """
Contents/Info.plist
Contents/Resources/PairFinder.icns
Contents/Resources/LICENSE
Contents/Resources/CARGO-THIRD-PARTY-NOTICES.txt
Contents/Resources/LLVM-Compiler-RT/LICENSE.TXT
Contents/Resources/Rust-Standard-Library/COPYRIGHT-library.html
Contents/Resources/Rust-Standard-Library/compiler-builtins/LICENSE.txt
Contents/Resources/Rust-Standard-Library/compiler-builtins/libm/LICENSE.txt
Contents/Resources/Rust-Standard-Library/licenses/Apache-2.0.txt
Contents/Resources/Rust-Standard-Library/licenses/BSD-2-Clause.txt
Contents/Resources/Rust-Standard-Library/licenses/LLVM-exception.txt
Contents/Resources/Rust-Standard-Library/licenses/MIT.txt
Contents/Resources/Rust-Standard-Library/licenses/Unicode-3.0.txt
""".split()


def write_file(bundle, name, mode=0o644):
    path = bundle / name
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(name.encode())
    path.chmod(mode)


class ReleasePayloadTests(unittest.TestCase):
    def setUp(self):
        temporary = TemporaryDirectory(prefix="pairfinder-payload-test-")
        self.addCleanup(temporary.cleanup)
        directory = Path(temporary.name)
        self.candidate = directory / "candidate/PairFinder.app"
        self.extracted = directory / "extracted/PairFinder.app"
        for name in BASE_FILES:
            write_file(self.candidate, name)
        for name in RUST_HELPERS | {"Contents/MacOS/PairFinder"}:
            write_file(self.candidate, name, 0o755)

    def copy_to_extracted(self):
        copytree(self.candidate, self.extracted)
        write_file(self.extracted, "Contents/_CodeSignature/CodeResources")

    def add_drive_helper(self):
        write_file(self.candidate, "Contents/Helpers/pairfinder-drive-create", 0o755)
        for name in (
            "BUILD-INFO.txt",
            "modules/google.golang.org/api@v0.1.0/LICENSE",
            "modules/google.golang.org/api@v0.1.0/internal/third_party/uritemplates/LICENSE",
            "toolchain/go1.26.0/LICENSE",
        ):
            write_file(self.candidate, f"Contents/Resources/Go-Drive-Create/{name}")

    def test_accepts_the_standard_release_inventory(self):
        self.copy_to_extracted()

        self.assertEqual(
            verifier.verify_payload(self.candidate, self.extracted),
            (sorted(RUST_HELPERS), 11, 13),
        )

    def test_accepts_the_drive_release_inventory_with_module_and_toolchain_notices(self):
        self.add_drive_helper()
        self.copy_to_extracted()

        self.assertEqual(
            verifier.verify_payload(self.candidate, self.extracted),
            (sorted(RUST_HELPERS | {"Contents/Helpers/pairfinder-drive-create"}), 15, 17),
        )

    def test_rejects_replacing_an_expected_helper_with_another_well_formed_name(self):
        original = self.candidate / "Contents/Helpers/pairfinder-compare"
        original.rename(original.with_name("pairfinder-other"))
        self.copy_to_extracted()

        with self.assertRaisesRegex(ValueError, "pairfinder-compare.*pairfinder-other"):
            verifier.verify_payload(self.candidate, self.extracted)

    def test_rejects_unlisted_resource_present_in_both_candidate_and_zip(self):
        write_file(self.candidate, "Contents/Resources/unrelated.txt")
        self.copy_to_extracted()

        with self.assertRaisesRegex(ValueError, "Extra.*unrelated.txt"):
            verifier.verify_payload(self.candidate, self.extracted)

    def test_rejects_unlisted_file_at_the_root_of_the_go_notices(self):
        self.add_drive_helper()
        write_file(self.candidate, "Contents/Resources/Go-Drive-Create/unrelated.txt")
        self.copy_to_extracted()

        with self.assertRaisesRegex(ValueError, "Extra.*Go-Drive-Create/unrelated.txt"):
            verifier.verify_payload(self.candidate, self.extracted)


if __name__ == "__main__":
    unittest.main()
