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
        self.env = dict(os.environ, HOME=str(self.home), TMPDIR=str(self.home) + "/",
                        PATH=f"{self.mock}:/usr/bin:/bin")
        for path in ("bin/Quilla.icns", "Sources/quill/Info.plist"):
            (self.root / path).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy(ROOT / path, self.root / path)
        if MAC:
            directory = subprocess.check_output([
                "/usr/bin/swift", "-e", "import Foundation; print(FileManager.default.temporaryDirectory.path)"
            ], env=self.env, text=True, timeout=90).strip()
            self.lock = Path(directory) / f"{self.root.name}.lock"
            self.addCleanup(self.lock.unlink, missing_ok=True)
            helper = (ROOT / "bin/replace-app.swift").read_text()
            self.assertIn('temporaryDirectory.appendingPathComponent("quill.lock")', helper)
            (self.root / "bin/replace-app.swift").write_text(helper.replace("quill.lock", self.lock.name))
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
            if [ "$FAIL" = rollback ]; then mv "$2" "$HOME/interference"; exit 11; fi
        """)

    def tool(self, path, body):
        path.write_text("#!/bin/sh\nset -e\n" + body)
        path.chmod(0o700)

    def package(self, failure=""):
        return subprocess.run(["sh", "bin/package-app.sh"], cwd=self.root, env=dict(self.env, FAIL=failure),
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

    @unittest.skipUnless(MAC, "requires Apple codesign")
    def test_codesign_requires_the_local_identifier(self):
        self.tool(self.mock / "swift", """
            if [ "$1" != build ]; then exec /usr/bin/swift "$@"; fi
            mkdir -p .build/release
            echo 'int main(void) { return 0; }' | /usr/bin/clang -x c - -o .build/release/quill
        """)
        self.tool(self.mock / "codesign", """
            if [ "$1" = --verify ]; then exec /usr/bin/codesign "$@"; fi
            test "$1" = --force && test "$3" = quill-local || exit 6
            id=$5
            if [ "$FAIL" = identifier ]; then id=com.example.other; fi
            /usr/bin/codesign --force --sign - --timestamp=none --identifier "$id" "$6"
            /usr/bin/codesign --verify --deep --strict "$6"
            echo "$id" > "$HOME/valid-signature"
        """)
        self.tool(self.home / "register", 'touch "$HOME/registrations"')
        self.original()
        result = self.package("identifier")
        self.assertEqual((self.home / "valid-signature").read_text(), "com.example.other\n")
        self.assertEqual(result.returncode, 3, result.stderr)
        self.assertEqual(self.binary.read_bytes(), b"original\n")
        self.assertFalse((self.home / "registrations").exists())
        self.assertEqual(list(self.app.parent.iterdir()), [self.app])

        result = self.package()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((self.home / "registrations").exists())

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
        with self.lock.open("w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            result = self.package()
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("Recorder busy", result.stderr)
        self.assertEqual(self.binary.read_bytes(), b"original\n")
        self.assertEqual(list(self.app.parent.iterdir()), [self.app])

    @unittest.skipUnless(MAC, "requires Darwin renamex_np")
    def test_interrupted_rollback_keeps_recovery_copy(self):
        self.original()
        result = self.package("rollback")
        self.assertNotEqual(result.returncode, 0)
        backup, = self.app.parent.glob(".quill.*/quill.app")
        self.assertIn(str(backup.parent), result.stderr)
        self.assertEqual((backup / "Contents/MacOS/quill").read_bytes(), b"original\n")


if __name__ == "__main__":
    unittest.main()
