import os
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from macos import test_verify
import gate

cloud = test_verify.cloud
verify = test_verify.verify

SOURCE = Path(__file__).parent
SCRIPTS = SOURCE / "ci_scripts"
TEAM = verify.TEAM
SIGNED = f"""Package "Quilla.pkg":
   Status: signed by a developer certificate issued by Apple (Development)
   Signed with a trusted timestamp on: 2026-12-24 14:25:00 +0000
   Certificate Chain:
    1. 3rd Party Mac Developer Installer: Example Person ({TEAM})
       Expires: 2027-12-24 00:00:00 +0000
       SHA256 Fingerprint:
           00 11 22 33
       ------------------------------------------------------------------------
    2. Apple Worldwide Developer Relations Certification Authority
       Expires: 2030-02-20 00:00:00 +0000
    3. Apple Root CA
       Expires: 2035-02-09 21:40:36 +0000
"""


class GateTests(unittest.TestCase):
    def test_first_failure_maps_to_the_tagged_test(self):
        root = SOURCE.parent
        cases = list(gate.cases(root))
        name = "loginBootstrapFailureRestoresPreviousState"
        index = next(i for i, case in enumerate(cases) if case[2] == name)
        log = f"✘ Test {name}() recorded an issue at InstallTests.swift:41:2\n"
        self.assertEqual(gate.failure(root, log + "Test unknown() recorded an issue"), list(gate.decoder(root))[index][0])
        self.assertEqual(gate.failure(root, "Test unknown() recorded an issue"), 71)
        self.assertEqual(gate.failure(root, "Test run started.\nKilled"), 83)
        self.assertEqual(gate.failure(root, "Test run started.\nerror: Exited with unexpected signal code 4"), 82)
        self.assertEqual(gate.failure(root, "error: missing dependency"), 70)

    def test_no_tests_and_timed_out_checks_fail_closed(self):
        with patch("builtins.print"), patch.object(gate.subprocess, "run") as run:
            run.return_value = subprocess.CompletedProcess([], 0, "Test run with 0 tests passed")
            with self.assertRaises(SystemExit) as error:
                gate.gate(SOURCE.parent, SOURCE)
            self.assertEqual(error.exception.code, 81)
            run.side_effect = subprocess.TimeoutExpired("swift", 420)
            with self.assertRaises(SystemExit) as error:
                gate.gate(SOURCE.parent, SOURCE)
            self.assertEqual(error.exception.code, 80)

    def test_large_suite_has_no_overflow_or_stage_code_collisions(self):
        cases = [(Path("Test.swift"), i, f"check{i}") for i in range(400)]
        with patch.object(gate, "cases", return_value=cases):
            codes = [code for code, _ in gate.decoder(SOURCE)]
            self.assertEqual(len(codes), 400)
            self.assertEqual(len(set(codes)), 200)
            self.assertTrue(all(16 <= n <= 69 or 100 <= n <= 254 for n in codes))
            self.assertEqual(gate.failure(SOURCE, "Test Suite.check399() recorded an issue"), codes[-1])
            self.assertEqual(gate.failure(SOURCE, "Test check399() failed after 1 second"), codes[-1])


class StampTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.repository = Path(directory.name)
        (self.repository / "macos").mkdir()
        self.config = self.repository / "macos/Quilla.xcconfig"
        shutil.copy(SOURCE / "Quilla.xcconfig", self.config)

    def stamp(self, build):
        environment = {"CI_PRIMARY_REPOSITORY_PATH": str(self.repository)}
        if build is not None:
            environment["CI_BUILD_NUMBER"] = build
        with patch("builtins.print"):
            cloud.stamp(environment)

    def test_checked_in_settings_take_the_cloud_build_number_and_nothing_else(self):
        before = self.config.read_text().splitlines()
        self.stamp("12345")
        after = self.config.read_text().splitlines()
        changed = [(old, new) for old, new in zip(before, after) if old != new]
        self.assertEqual(changed, [("CURRENT_PROJECT_VERSION = 1", "CURRENT_PROJECT_VERSION = 12345")])
        self.assertEqual(len(before), len(after))

    def test_rejects_anything_but_a_positive_integer(self):
        for build in (None, "", "0", "007", "1.2", "12a", "-3", " 4", "4\n"):
            with self.subTest(build=build), self.assertRaisesRegex(SystemExit, "CI_BUILD_NUMBER"):
                self.stamp(build)
        self.assertIn("CURRENT_PROJECT_VERSION = 1\n", self.config.read_text())

    def test_refuses_ambiguous_or_missing_version_lines(self):
        original = self.config.read_text()
        for text in (original.replace("CURRENT_PROJECT_VERSION = 1\n", ""),
                     original + "CURRENT_PROJECT_VERSION = 2\n",
                     original.replace("CURRENT_PROJECT_VERSION = 1", "CURRENT_PROJECT_VERSION = $(BUILD)")):
            with self.subTest(text=text[-60:]), self.assertRaisesRegex(SystemExit, "exactly one"):
                self.config.write_text(text)
                self.stamp("7")
            self.assertEqual(self.config.read_text(), text)

    def test_pinned_identity_matches_the_project(self):
        project = (SOURCE / "Quilla.xcodeproj/project.pbxproj").read_text()
        self.assertEqual(project.count(f"PRODUCT_BUNDLE_IDENTIFIER = {cloud.BUNDLE};"), 2)
        self.assertEqual(project.count(f"DEVELOPMENT_TEAM = {TEAM};"), 2)
        self.assertEqual(plistlib.loads((SOURCE / "ExportOptions.plist").read_bytes())["teamID"], TEAM)
        self.assertIn(f"MARKETING_VERSION = {verify.VERSION}\n", (SOURCE / "Quilla.xcconfig").read_text())


class InstallerTests(unittest.TestCase):
    def check(self, text, code=0):
        result = subprocess.CompletedProcess([], code, stdout=text, stderr="")
        with patch.object(cloud.subprocess, "run", return_value=result) as run:
            cloud.installer(Path("Quilla.pkg"))
        self.assertEqual(run.call_args.args[0], ["pkgutil", "--check-signature", Path("Quilla.pkg")])

    def test_accepts_apple_issued_mac_app_store_installer_from_the_team(self):
        self.check(SIGNED)
        self.check(SIGNED.replace("3rd Party Mac Developer Installer", "Mac Installer Distribution"))

    def test_rejects_unsigned_untrusted_and_lapsed_packages(self):
        unsigned = 'Package "Quilla.pkg":\n   Status: no signature\n'
        with self.assertRaisesRegex(SystemExit, "signature check failed"):
            self.check(unsigned, code=1)
        with self.assertRaisesRegex(SystemExit, "signature check failed"):
            self.check(SIGNED, code=1)
        for status in ("signed by untrusted certificate", "signed by a certificate that has since expired",
                       "signed by a certificate that has been revoked", "invalid signature", "no signature"):
            with self.subTest(status=status), self.assertRaisesRegex(SystemExit, "signature check failed"):
                self.check(SIGNED.replace("signed by a developer certificate issued by Apple (Development)", status))
        with self.assertRaisesRegex(SystemExit, "signature check failed"):
            self.check(SIGNED + "   Status: signed twice\n")

    def test_rejects_other_teams_channels_and_roots(self):
        for old, new, message in (
            (f"({TEAM})", "(LEGACY1234)", "wrong team"),
            (f"({TEAM})", f"({TEAM}) Extra", "wrong team"),
            ("3rd Party Mac Developer Installer", "Developer ID Installer", "Mac App Store"),
            ("3rd Party Mac Developer Installer", "Apple Distribution", "Mac App Store"),
            ("3. Apple Root CA", "3. Example Root CA", "anchored to Apple"),
        ):
            with self.subTest(new=new), self.assertRaisesRegex(SystemExit, message):
                self.check(SIGNED.replace(old, new))
        self_signed = SIGNED.split("    2.")[0].replace("3rd Party Mac Developer Installer: Example Person", "Apple Root CA")
        with self.assertRaisesRegex(SystemExit, "anchored to Apple"):
            self.check(self_signed)


class ExportTests(unittest.TestCase):
    """Runs the strict app checks through the cloud entry point, on a synthetic installer."""

    def setUp(self):
        self.fixture = fixture = test_verify.VerifyTests("provision")
        fixture.setUp()
        self.addCleanup(fixture.doCleanups)
        fixture.provision()
        self.app = fixture.app
        self.export = self.app.parent / "export"
        self.export.mkdir()
        (self.export / "Quilla.pkg").write_bytes(b"synthetic")
        (self.export / "ExportOptions.plist").touch()
        self.payload = "Quilla.pkg/Payload/Quilla.app"
        self.environment = {
            "CI_XCODEBUILD_ACTION": "archive", "CI_XCODEBUILD_EXIT_CODE": "0", "CI_BUILD_NUMBER": "1",
            "CI_APP_STORE_SIGNED_APP_PATH": str(self.export), "CI_COMMIT": "0" * 40,
            "CI_BUNDLE_ID": cloud.BUNDLE, "CI_TEAM_ID": "00000000-0000-0000-0000-000000000000",
        }
        info = self.app / "Contents/Info.plist"
        info.write_bytes(plistlib.dumps(dict(plistlib.loads(info.read_bytes()), CFBundleIdentifier=cloud.BUNDLE)))
        self.identify()
        binary = self.app / "Contents/MacOS/Quilla"
        binary.parent.mkdir()
        binary.write_bytes(bytes.fromhex("cffaedfe") + b"synthetic executable")
        self.linked = b"Quilla:\n\t/usr/lib/libSystem.B.dylib (compatibility version 1.0.0, current version 1.0.0)\n"
        self.imported = b"_SecItemAdd\n_kSecClass\n"
        self.installer = SIGNED
        self.notes = "Synthetic notes"
        self.inspected = []

    def identify(self):
        identifier = f"{TEAM}.{cloud.BUNDLE}"
        for values in (self.fixture.rights, self.fixture.grants):
            values[test_verify.APP_ID] = identifier
        self.fixture.rights[test_verify.GROUPS] = [identifier]

    def output(self, tool, *args):
        if tool == "pkgutil":
            self.assertEqual(args[:2], ("--expand-full", self.export / "Quilla.pkg"))
            for payload in [self.payload] if isinstance(self.payload, str) else self.payload:
                shutil.copytree(self.app, args[2] / payload)
            return b""
        if tool == "security":
            self.assertEqual(args[:3], ("cms", "-D", "-i"))
            return plistlib.dumps(self.fixture.profile)
        if tool == "codesign":
            self.inspected.append(args[-1])
        if tool == "otool":
            return self.linked
        return self.fixture.output(tool, *args) + (b"\n" + self.imported if tool == "nm" else b"")

    def exported(self):
        signature = subprocess.CompletedProcess([], 0, stdout=self.installer, stderr="")
        with patch.object(verify, "output", side_effect=self.output), patch("builtins.print") as printed, \
                patch.object(cloud.subprocess, "run", return_value=signature), \
                patch.object(cloud.notes, "write", return_value=self.notes) as self.noted:
            cloud.exported(self.environment)
        return [" ".join(map(str, call.args)) for call in printed.call_args_list]

    def test_verifies_the_one_app_inside_the_signed_installer(self):
        lines = self.exported()
        self.assertEqual(lines[-2:], [f"Verified Apple's App Store export of {'0' * 40} as build 1.",
                                      "Wrote 15 characters of tester notes."])
        self.noted.assert_called_once_with(self.environment, verify.VERSION)
        self.notes = None
        self.assertEqual(self.exported()[-1], "Tester notes were not written.")
        self.assertIn("- Operating-system security calls (2): _SecItemAdd, _kSecClass", lines)
        self.assertIn("- No sources were scanned.", lines)
        self.assertIn("  Quilla.pkg (9 bytes)", lines)
        self.assertEqual({path.name for path in self.inspected}, {"Quilla.app"})
        self.assertTrue(all("expanded/Quilla.pkg/Payload" in str(path) for path in self.inspected))
        self.assertFalse(self.inspected[0].exists())

    def test_other_actions_have_nothing_to_verify(self):
        for action in ("build", "test-without-building", "build-for-testing", "analyze", None):
            with self.subTest(action=action), patch.object(verify, "output", side_effect=AssertionError), \
                    patch.object(cloud.subprocess, "run", side_effect=AssertionError), patch("builtins.print"):
                cloud.exported({"CI_XCODEBUILD_ACTION": action} if action else {})

    def test_stale_build_number_or_another_product_fails(self):
        for name, value, message in (
            ("CI_BUILD_NUMBER", "2", "Unexpected CFBundleVersion"), ("CI_BUILD_NUMBER", "", "CI_BUILD_NUMBER"),
            ("CI_XCODEBUILD_EXIT_CODE", "65", "archive failed"), ("CI_BUNDLE_ID", "com.example.other", "CI_BUNDLE_ID"),
        ):
            with self.subTest(name=name, value=value), patch.dict(self.environment, {name: value}), \
                    self.assertRaisesRegex(SystemExit, message):
                self.exported()
        del self.environment["CI_XCODEBUILD_EXIT_CODE"]
        with self.assertRaisesRegex(SystemExit, "archive failed"):
            self.exported()

    def test_missing_ambiguous_or_unsigned_exports_fail(self):
        for location, message in (("", "names no App Store export"), (str(self.export / "missing"), "does not exist")):
            with self.subTest(location=location), self.assertRaisesRegex(SystemExit, message), \
                    patch.dict(self.environment, CI_APP_STORE_SIGNED_APP_PATH=location):
                self.exported()
        self.installer = 'Package "Quilla.pkg":\n   Status: no signature\n'
        with self.assertRaisesRegex(SystemExit, "signature check failed"):
            self.exported()
        self.installer = SIGNED
        (self.export / "Other.pkg").touch()
        with self.assertRaisesRegex(SystemExit, "more than one installer"):
            self.exported()
        (self.export / "Other.pkg").unlink()
        (self.export / "Quilla.pkg").rename(self.export / "Quilla.app")
        with self.assertRaisesRegex(SystemExit, "holds an app but no installer"):
            self.exported()
        with self.assertRaisesRegex(SystemExit, "holds an app but no installer"), \
                patch.dict(self.environment, CI_APP_STORE_SIGNED_APP_PATH=str(self.export / "Quilla.app")):
            self.exported()
        (self.export / "Quilla.app").unlink()
        with self.assertRaisesRegex(SystemExit, "holds no installer package"):
            self.exported()
        (self.export / "Quilla.pkg").mkdir()
        with self.assertRaisesRegex(SystemExit, "holds no installer package"):
            self.exported()

    def test_empty_product_variables_and_dangling_links_do_not_fail_a_good_export(self):
        (self.export / "Dangling.log").symlink_to(self.export / "missing")
        with patch.dict(self.environment, CI_BUNDLE_ID="", CI_TEAM_ID=""):
            lines = self.exported()
        self.assertIn("  Dangling.log (%d bytes)" % (self.export / "Dangling.log").lstat().st_size, lines)
        self.assertTrue(lines[-2].startswith("Verified Apple's App Store export"))

    def test_export_path_may_name_the_installer_itself(self):
        with patch.dict(self.environment, CI_APP_STORE_SIGNED_APP_PATH=str(self.export / "Quilla.pkg")):
            self.assertIn("  Quilla.pkg (9 bytes)", self.exported())

    def test_installer_must_hold_exactly_one_quilla(self):
        for payload in ([], ["Quilla.pkg/Payload/Quilla.app", "Helper.pkg/Payload/Helper.app"],
                        ["Quilla.pkg/Payload/Other.app"]):
            with self.subTest(payload=payload), self.assertRaisesRegex(SystemExit, "exactly one Quilla.app"):
                self.payload = payload
                self.exported()
        self.payload = ["Quilla.pkg/Payload/Quilla.app", "Quilla.pkg/Payload/Quilla.app/Contents/Helpers/Nested.app"]
        with self.assertRaisesRegex(SystemExit, "Embedded code.*Nested.app"):
            self.exported()

    def test_signed_app_failures_fail_the_cloud_build(self):
        del self.fixture.grants[test_verify.GROUPS]
        with self.assertRaisesRegex(SystemExit, "profile.*Keychain"):
            self.exported()
        self.fixture.provision()
        with self.assertRaisesRegex(SystemExit, "Wrong Mac app ID"):
            self.exported()
        self.identify()
        self.exported()
        self.fixture.profile["ProvisionedDevices"] = ["synthetic"]
        with self.assertRaisesRegex(SystemExit, "Not an App Store distribution profile"):
            self.exported()
        del self.fixture.profile["ProvisionedDevices"]
        self.fixture.rights["com.apple.security.app-sandbox"] = False
        with self.assertRaisesRegex(SystemExit, "Missing entitlement: com.apple.security.app-sandbox"):
            self.exported()

    def test_signed_app_with_new_encryption_fails_the_cloud_build(self):
        self.imported += b"_CCCrypt\n"
        with self.assertRaisesRegex(SystemExit, "surface changed.*_CCCrypt"):
            self.exported()
        self.noted.assert_not_called()
        self.imported = b""
        self.linked += b"\t@rpath/libcrypto.3.dylib (compatibility version 3.0.0, current version 3.0.0)\n"
        with self.assertRaisesRegex(SystemExit, "outside the operating system"):
            self.exported()

    @unittest.skipUnless(sys.platform == "darwin", "requires Apple pkgutil, productbuild and codesign")
    def test_real_unsigned_installer_is_rejected_then_expanded_to_its_one_app(self):
        (self.app / "Contents/embedded.provisionprofile").unlink(missing_ok=True)
        binary = self.app / "Contents/MacOS/Quilla"
        subprocess.run(["/usr/bin/clang", "-x", "c", "-", "-o", binary],
                       input=b"int main(void) { return 0; }", check=True)
        subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", "--timestamp=none", self.app], check=True)
        package = self.export / "Quilla.pkg"
        package.unlink()
        subprocess.run(["/usr/bin/productbuild", "--component", self.app, "/Applications", package],
                       check=True, capture_output=True)
        with patch("builtins.print"), self.assertRaisesRegex(SystemExit, "signature check failed"):
            cloud.exported(self.environment)
        with patch("builtins.print"), patch.object(cloud, "installer"), patch.object(cloud.notes, "write"), \
                self.assertRaisesRegex(SystemExit, "Missing recorder dependency"):
            cloud.exported(self.environment)


class HookTests(unittest.TestCase):
    def run_hook(self, name, **environment):
        return subprocess.run([SCRIPTS / name], capture_output=True, text=True, cwd="/",
                              env={"PATH": os.environ["PATH"], **environment})

    def test_hooks_are_executable_and_named_for_xcode_cloud(self):
        hooks = sorted(path.name for path in SCRIPTS.glob("ci_*.sh"))
        self.assertEqual(hooks, ["ci_post_xcodebuild.sh", "ci_pre_xcodebuild.sh"])
        self.assertEqual(SCRIPTS.parent, (SOURCE / "Quilla.xcodeproj").parent)
        for name in hooks:
            self.assertTrue(os.access(SCRIPTS / name, os.X_OK), name)
            self.assertEqual((SCRIPTS / name).read_text().splitlines()[0], "#!/bin/bash")
            subprocess.run(["bash", "-n", SCRIPTS / name], check=True)
        self.assertFalse(any(path.is_symlink() for path in SCRIPTS.iterdir()))

    def test_pre_hook_stamps_a_cloud_checkout_from_any_directory(self):
        with tempfile.TemporaryDirectory() as directory:
            (Path(directory) / "macos").mkdir()
            config = shutil.copy(SOURCE / "Quilla.xcconfig", Path(directory) / "macos/Quilla.xcconfig")
            result = self.run_hook("ci_pre_xcodebuild.sh", CI_BUILD_NUMBER="42", CI_PRIMARY_REPOSITORY_PATH=directory)
            self.assertEqual((result.returncode, result.stdout), (0, "Stamped build 42.\n"), result.stderr)
            self.assertIn("CURRENT_PROJECT_VERSION = 42\n", Path(config).read_text())
            result = self.run_hook("ci_pre_xcodebuild.sh", CI_PRIMARY_REPOSITORY_PATH=directory)
            self.assertEqual((result.returncode, result.stderr),
                             (11, "error: Quilla cloud check 11: Expected a positive integer CI_BUILD_NUMBER\n"))

    def test_archive_and_tag_require_the_checkout_before_stamping(self):
        with tempfile.TemporaryDirectory() as directory:
            for trigger in ({"CI_TAG": "synthetic"}, {"CI_XCODEBUILD_ACTION": "archive"}):
                result = self.run_hook("ci_pre_xcodebuild.sh", CI_BUILD_NUMBER="42",
                                       CI_PRIMARY_REPOSITORY_PATH=directory, **trigger)
                self.assertEqual(result.returncode, 72)

    def test_post_hook_fails_an_archive_without_an_export_and_passes_other_actions(self):
        result = self.run_hook("ci_post_xcodebuild.sh", CI_XCODEBUILD_ACTION="build", CI_XCODEBUILD_EXIT_CODE="0")
        self.assertEqual((result.returncode, result.stdout), (0, "Nothing to verify for the build action.\n"))
        result = self.run_hook("ci_post_xcodebuild.sh", CI_XCODEBUILD_ACTION="archive",
                               CI_XCODEBUILD_EXIT_CODE="0", CI_BUILD_NUMBER="42")
        self.assertEqual((result.returncode, result.stderr),
                         (18, "error: Quilla cloud check 18: CI_APP_STORE_SIGNED_APP_PATH names no App Store export\n"))
        result = self.run_hook("ci_post_xcodebuild.sh", CI_XCODEBUILD_ACTION="archive", CI_XCODEBUILD_EXIT_CODE="65")
        self.assertEqual(result.returncode, 10)


class CodeTests(unittest.TestCase):
    """Apple's summary on GitHub shows only the hook's exit code, so each check needs its own."""

    def messages(self):
        found = []
        for name in ("cloud.py", "verify.py", "encryption.py"):
            text = (SCRIPTS / name).read_text()
            for call in re.finditer(r"\bcheck\(", text):
                depth, end = 1, call.end()
                while depth:
                    depth += {"(": 1, ")": -1}.get(text[end], 0)
                    end += 1
                message = " ".join(re.findall(r'f?"((?:[^"\\]|\\.)*)"', text[call.end():end]))
                if message and "check failed" not in message and "Expected stamp or verify" not in message:
                    found.append(message.replace("{source}", "app"))
        return found

    def test_every_check_has_a_code_and_codes_fit_an_exit_status(self):
        numbers = [number for number, _ in cloud.CODES]
        self.assertEqual(len(numbers), len(set(numbers)))
        self.assertTrue(all(2 < number < 90 for number in numbers))
        messages = self.messages()
        self.assertGreater(len(messages), 40)
        for message in messages:
            with self.subTest(message=message):
                self.assertNotEqual(cloud.code(message), 90)
        self.assertEqual(cloud.code("A check nobody has numbered yet"), 90)

    def test_distinct_failures_get_distinct_codes(self):
        expected = {
            "xcodebuild archive failed: no export to verify": 10, "Unexpected CI_BUNDLE_ID": 12,
            "The App Store export holds an app but no installer package": 28,
            "The App Store export holds no installer package": 29,
            "The App Store export holds more than one installer package": 21,
            "Installer is signed by the wrong team": 25, "pkgutil --expand-full check failed": 26,
            "Unexpected CFBundleVersion": 31, "Unexpected LSMinimumSystemVersion": 33,
            "Missing usage description NSAudioCaptureUsageDescription": 34, "xattr -r check failed": 36,
            "lipo -verify_arch check failed": 37, "codesign --verify --deep --strict check failed": 40,
            "codesign --display --entitlements --xml check failed": 41,
            "Missing entitlement: com.apple.security.app-sandbox": 42, "codesign --verify -R check failed": 43,
            "Mac TestFlight requires an embedded provisioning profile": 44, "security -D -i check failed": 45,
            "Wrong Mac app ID in the app": 49, "Wrong Mac app ID in the profile": 50, "Wrong team in the profile": 52,
            "Provisioning profile does not authorize the private Keychain group": 55,
            "Embedded code that this inventory does not cover: Contents/Frameworks/X": 62,
            "otool -L check failed": 63, "Encryption surface changed. Review": 67,
        }
        self.assertEqual({message: cloud.code(message) for message in expected}, expected)

    def test_real_tool_failures_carry_their_options(self):
        with self.assertRaisesRegex(SystemExit, "^false --strict -R check failed$"):
            verify.output("false", "--strict", "-R", "=requirement", Path("/tmp/app"), "-")

    def test_unexpected_errors_exit_91_and_checks_exit_with_their_code(self):
        with patch.object(cloud, "exported", side_effect=KeyError("ExpirationDate")), patch("sys.stderr"), \
                self.assertRaises(SystemExit) as failure:
            cloud.main(["verify"], {})
        self.assertEqual(failure.exception.code, 91)
        with patch.object(cloud, "exported", side_effect=SystemExit("Wrong team in the app")), patch("sys.stderr"), \
                self.assertRaises(SystemExit) as failure:
            cloud.main(["verify"], {})
        self.assertEqual(failure.exception.code, 51)
        with patch.object(cloud, "exported") as exported:
            cloud.main(["verify"], {"CI": "TRUE"})
        exported.assert_called_once_with({"CI": "TRUE"})
