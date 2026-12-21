import fcntl
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
MAC = sys.platform == "darwin"
REGISTER = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"


class PackageTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="package test ")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.home = self.root / "Test home"
        self.app = self.home / "Applications/quill.app"
        self.binary = self.app / "Contents/MacOS/quill"
        self.mock = self.root / "mock tools"
        self.mock.mkdir()
        self.home.mkdir()
        for path in ("bin/Quilla.icns", "bin/replace-app.swift", "Sources/quill/Info.plist"):
            (self.root / path).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy(ROOT / path, self.root / path)
        script = (ROOT / "bin/package-app.sh").read_text()
        self.assertIn(REGISTER, script)
        (self.root / "bin/package-app.sh").write_text(script.replace(REGISTER, '"$HOME/register"'))
        self.tool(self.mock / "swift", """
            if [ "$1" != build ]; then exec /usr/bin/swift "$@"; fi
            test "$FAIL" != build || exit 5
            mkdir -p .build/release
            echo candidate > .build/release/quill
            chmod +x .build/release/quill
        """)
        self.tool(self.mock / "codesign", """
            case "$1" in
              --force)
                test "$3" = quill-local && test "$5" = com.swarajban.quill || exit 6
                test "$6" != "$HOME/Applications/quill.app" || exit 7
                echo signed >> "$6/Contents/MacOS/quill"
                test "$FAIL" != sign ;;
              --verify)
                test "$2" = --deep && test "$3" = --strict || exit 8
                grep -q signed "$6/Contents/MacOS/quill"
                test "$FAIL" != verify ;;
              *) exit 9 ;;
            esac
        """)
        self.tool(self.home / "register", """
            test "$1" = -f && test "$2" = "$HOME/Applications/quill.app" || exit 10
            head -1 "$2/Contents/MacOS/quill" >> "$HOME/registrations"
            if [ "$FAIL" = register ]; then grep -q original "$2/Contents/MacOS/quill"; fi
        """)

    def tool(self, path, body):
        path.write_text("#!/bin/sh\nset -e\n" + body)
        path.chmod(0o700)

    def package(self, failure=""):
        env = dict(os.environ, HOME=str(self.home), TMPDIR=str(self.home) + "/",
                   PATH=f"{self.mock}:/usr/bin:/bin", FAIL=failure)
        return subprocess.run(["sh", "bin/package-app.sh"], cwd=self.root, env=env,
                              capture_output=True, text=True, timeout=90)

    def original(self):
        self.binary.parent.mkdir(parents=True)
        self.binary.write_text("original\n")
        (self.app / "old resource").write_bytes(b"old")

    def test_build_sign_verify_and_copy_failures_leave_original_untouched(self):
        self.original()
        for failure in ("build", "sign", "verify", "copy"):
            with self.subTest(failure=failure):
                if failure == "copy":
                    (self.root / "bin/Quilla.icns").unlink()
                result = self.package(failure)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(self.binary.read_bytes(), b"original\n")
                self.assertEqual((self.app / "old resource").read_bytes(), b"old")
                self.assertFalse((self.app / "Contents/Info.plist").exists())
                self.assertEqual(list(self.app.parent.iterdir()), [self.app])
                self.assertFalse((self.home / "registrations").exists())

    @unittest.skipUnless(MAC, "requires Darwin renamex_np")
    def test_clean_install_and_upgrade(self):
        result = self.package()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.binary.read_text(), "candidate\nsigned\n")
        self.assertEqual(list(self.app.parent.iterdir()), [self.app])
        (self.app / "old resource").write_bytes(b"old")
        result = self.package()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse((self.app / "old resource").exists())
        backup, = self.app.parent.glob(".quill.*/quill.app")
        self.assertIn(str(backup), result.stdout)
        self.assertEqual((backup / "old resource").read_bytes(), b"old")

    @unittest.skipUnless(MAC, "requires Darwin renamex_np")
    def test_registration_failure_rolls_back(self):
        self.assertNotEqual(self.package("register").returncode, 0)
        self.assertEqual(list(self.app.parent.iterdir()), [])
        self.original()
        self.assertNotEqual(self.package("register").returncode, 0)
        self.assertEqual(self.binary.read_bytes(), b"original\n")
        self.assertEqual((self.app / "old resource").read_bytes(), b"old")
        self.assertEqual(list(self.app.parent.iterdir()), [self.app])
        self.assertEqual((self.home / "registrations").read_text(), "candidate\ncandidate\noriginal\n")

    @unittest.skipUnless(MAC, "requires Darwin recorder lock")
    def test_running_recorder_blocks_swap(self):
        self.original()
        with (self.home / "quill.lock").open("w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            result = self.package()
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("Recorder busy", result.stderr)
        self.assertEqual(self.binary.read_bytes(), b"original\n")
        self.assertEqual(list(self.app.parent.iterdir()), [self.app])


if __name__ == "__main__":
    unittest.main()
