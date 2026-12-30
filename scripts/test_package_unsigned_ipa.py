"""Exercise the actual IPA packager with tiny inert bundle fixtures (no Apple SDK)."""
import plistlib
import shutil
import subprocess
import tempfile
import unittest
import zipfile
from pathlib import Path


SCRIPT = Path(__file__).with_name("package_unsigned_ipa.sh")


@unittest.skipUnless(shutil.which("zip") and shutil.which("unzip"), "Info-ZIP is required")
class PackageUnsignedIPATests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.app = self.root / "PrivateMusic.app"
        self.watch = self.app / "PlugIns" / "PrivateMusicWatch.app"
        self.bundle(self.app, "PrivateMusic")
        self.bundle(self.watch, "PrivateMusicWatch")
        self.output = self.root / "artifact.ipa"

    @staticmethod
    def bundle(path, name):
        path.mkdir(parents=True)
        with (path / "Info.plist").open("wb") as stream:
            plistlib.dump({"CFBundleExecutable": name}, stream)
        binary = path / name
        binary.write_bytes(b"mock executable; never run")
        binary.chmod(0o755)

    def run_package(self, *args):
        return subprocess.run(
            ["bash", str(SCRIPT), *args, str(self.app), str(self.output)],
            capture_output=True, text=True, check=False,
        )

    def test_full_archive(self):
        result = self.run_package()
        self.assertEqual(result.returncode, 0, result.stderr)
        with zipfile.ZipFile(self.output) as archive:
            self.assertIn("Payload/PrivateMusic.app/PrivateMusic", archive.namelist())
            self.assertIn("Payload/PrivateMusic.app/PlugIns/PrivateMusicWatch.app/PrivateMusicWatch", archive.namelist())

    def test_iphone_only_archive(self):
        result = self.run_package("--strip-watch")
        self.assertEqual(result.returncode, 0, result.stderr)
        with zipfile.ZipFile(self.output) as archive:
            self.assertIn("Payload/PrivateMusic.app/PrivateMusic", archive.namelist())
            self.assertFalse(any("PrivateMusicWatch.app/" in n for n in archive.namelist()))

    def test_nested_info_plist_cannot_substitute_for_main_info_plist(self):
        (self.app / "Info.plist").unlink()
        self.output.write_bytes(b"previous good output")
        result = self.run_package()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("IPA is missing Payload/PrivateMusic.app/Info.plist", result.stderr)
        self.assertEqual(self.output.read_bytes(), b"previous good output")

    def test_missing_main_executable(self):
        (self.app / "PrivateMusic").unlink()
        result = self.run_package("--strip-watch")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(self.output.exists())
        self.assertIn("IPA is missing executable", result.stderr)

    def test_missing_watch_executable_rejected(self):
        (self.watch / "PrivateMusicWatch").unlink()
        result = self.run_package()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("IPA is missing executable", result.stderr)

    def test_non_executable_binary_rejected(self):
        (self.app / "PrivateMusic").chmod(0o644)
        result = self.run_package("--strip-watch")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Invalid application executable", result.stderr)


if __name__ == "__main__":
    unittest.main()
