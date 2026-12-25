import plistlib
import subprocess
import sys
import tempfile
import unittest
from datetime import datetime
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).parent / "ci_scripts"))
import cloud  # noqa: E402
import verify  # noqa: E402


TEAM = "8G7N7547R6"
BUNDLE = "com.example.quilla"
GROUPS = "keychain-access-groups"
APP_ID = "com.apple.application-identifier"
TEAM_ID = "com.apple.developer.team-identifier"


class VerifyTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.app = Path(directory.name) / "Quilla.app"
        contents = self.app / "Contents"
        (contents / "Resources").mkdir(parents=True)
        (contents / "Resources/Quilla.icns").touch()
        self.profile_path = contents / "embedded.provisionprofile"
        source = Path(__file__).parent
        info = plistlib.loads((source / "Info.plist").read_bytes())
        info.update(CFBundleIdentifier=BUNDLE, CFBundleVersion="1", CFBundleShortVersionString="1.0",
                    CFBundleExecutable="Quilla", DTPlatformName="macosx", LSMinimumSystemVersion="15.0")
        (contents / "Info.plist").write_bytes(plistlib.dumps(info))
        self.rights = plistlib.loads((source / "Quilla.entitlements").read_bytes())
        del self.rights[GROUPS]

    def provision(self, prefix=TEAM):
        self.profile_path.touch()
        identifier = f"{prefix}.{BUNDLE}"
        self.rights.update({APP_ID: identifier, TEAM_ID: TEAM, GROUPS: [identifier]})
        self.grants = {APP_ID: identifier, TEAM_ID: TEAM, GROUPS: [f"{prefix}.*"]}
        self.profile = {"TeamIdentifier": [TEAM], "ApplicationIdentifierPrefix": [prefix],
                        "ExpirationDate": datetime(2099, 1, 1), "Entitlements": self.grants}

    def output(self, tool, *args):
        if tool == "nm":
            return b"AVAudioEngine AudioHardwareCreateProcessTap AudioHardwareCreateAggregateDevice"
        if tool == "codesign" and "--display" in args:
            return plistlib.dumps(self.rights)
        if tool == "security":
            self.assertEqual(args, ("cms", "-D", "-i", self.profile_path))
            return plistlib.dumps(self.profile)
        return b""

    def verify(self, rehearsal=False):
        with patch.object(verify, "output", side_effect=self.output) as output, patch("builtins.print"):
            verify.verify(self.app, "1", BUNDLE, rehearsal)
        return [call.args for call in output.call_args_list if "-R" in call.args]

    def test_export_requires_literal_apple_anchor_and_team(self):
        self.provision()
        requirement = f'=anchor apple generic and certificate leaf[subject.OU] = "{TEAM}"'
        self.assertEqual(self.verify(), [("codesign", "--verify", "-R", requirement, self.app)])

    def test_calendar_needs_usage_description_and_sandbox_access(self):
        key = "NSCalendarsFullAccessUsageDescription"
        local = Path(__file__).parent.parent / "Sources/quill/Info.plist"
        self.assertTrue(plistlib.loads(local.read_bytes())[key].strip())
        del self.rights["com.apple.security.personal-information.calendars"]
        with self.assertRaisesRegex(SystemExit, "Missing entitlement: .*calendars"):
            self.verify(rehearsal=True)
        plist = self.app / "Contents/Info.plist"
        info = plistlib.loads(plist.read_bytes())
        del info[key]
        plist.write_bytes(plistlib.dumps(info))
        with self.assertRaisesRegex(SystemExit, key):
            self.verify(rehearsal=True)

    @unittest.skipUnless(sys.platform == "darwin", "requires Apple codesign")
    def test_export_requirement_parses_but_rejects_ad_hoc_signature(self):
        self.provision()
        command, = self.verify()
        self.profile_path.unlink()
        binary = self.app / "Contents/MacOS/Quilla"
        binary.parent.mkdir()
        subprocess.run(["/usr/bin/clang", "-x", "c", "-", "-o", binary],
                       input=b"int main(void) { return 0; }", check=True)
        subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", "--timestamp=none", self.app], check=True)
        subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", self.app], check=True)
        result = subprocess.run(command, capture_output=True, text=True)
        self.assertEqual(result.returncode, 3, result.stderr)

    def test_profile_must_grant_private_group(self):
        self.provision()
        del self.grants[GROUPS]
        with self.assertRaisesRegex(SystemExit, "profile.*Keychain"):
            self.verify()

    def test_profile_may_grant_more_than_app_claims(self):
        self.provision()
        for grant in (f"{TEAM}.{BUNDLE}", f"{TEAM}.*", f"{TEAM}.com.example.*"):
            with self.subTest(grant=grant):
                self.grants[GROUPS] = ["com.apple.token", grant]
                self.verify()

    def test_invalid_or_unrelated_grants(self):
        self.provision()
        for grants in ([], f"{TEAM}.{BUNDLE}", [42], ["*"], ["OTHER12345.*"], [f"{TEAM}.com.other"],
                       [f"{TEAM}.com.ex*"], [f"{TEAM}.com.*.quilla"], [f"{TEAM}.com.example.quilla.*"]):
            with self.subTest(grants=grants), self.assertRaisesRegex(SystemExit, "profile.*Keychain"):
                self.grants[GROUPS] = grants
                self.verify()

    def test_app_cannot_claim_shared_or_wildcard_groups(self):
        self.provision()
        for claims in ([f"{TEAM}.*"], [f"{TEAM}.{BUNDLE}", f"{TEAM}.shared"]):
            with self.subTest(claims=claims), self.assertRaisesRegex(SystemExit, "only the private"):
                self.rights[GROUPS] = claims
                self.verify()

    def test_mac_rejects_legacy_prefix_even_when_app_and_profile_agree(self):
        self.provision("LEGACY1234")
        with self.assertRaisesRegex(SystemExit, "app ID prefix"):
            self.verify()

    def test_prefix_and_signing_team_must_each_match(self):
        self.provision()
        self.profile["ApplicationIdentifierPrefix"] = ["LEGACY1234"]
        with self.assertRaisesRegex(SystemExit, "app ID"):
            self.verify()
        self.provision()
        self.rights[TEAM_ID] = "LEGACY1234"
        with self.assertRaisesRegex(SystemExit, "Wrong team"):
            self.verify()
        self.provision()
        self.grants[APP_ID] = f"LEGACY1234.{BUNDLE}"
        with self.assertRaisesRegex(SystemExit, "Wrong Mac app ID"):
            self.verify()

    def test_only_rehearsal_omits_profile_and_keychain(self):
        self.verify(rehearsal=True)
        with self.assertRaisesRegex(SystemExit, "requires an embedded"):
            self.verify()
        self.profile_path.touch()
        with self.assertRaisesRegex(SystemExit, "Unexpected rehearsal"):
            self.verify(rehearsal=True)
        self.profile_path.unlink()
        self.rights[GROUPS] = [f"{TEAM}.{BUNDLE}"]
        with self.assertRaisesRegex(SystemExit, "Unexpected rehearsal"):
            self.verify(rehearsal=True)
