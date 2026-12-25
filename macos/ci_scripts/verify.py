import argparse
import plistlib
import subprocess
from datetime import datetime, timezone
from pathlib import Path


TEAM = "8G7N7547R6"
VERSION = "1.0"


def check(condition, message):
    if not condition:
        raise SystemExit(message)


def output(*command):
    result = subprocess.run(command, capture_output=True)
    options = [str(part) for part in command[1:] if str(part).startswith("-") and len(str(part)) > 1]
    check(result.returncode == 0, f"{' '.join([str(command[0]), *options])} check failed")
    return result.stdout


def verify(app, build, bundle, rehearsal):
    contents = app / "Contents"
    info = plistlib.loads((contents / "Info.plist").read_bytes())
    expected = {
        "CFBundleIdentifier": bundle,
        "CFBundleVersion": build,
        "CFBundleShortVersionString": VERSION,
        "CFBundlePackageType": "APPL",
        "CFBundleExecutable": "Quilla",
        "CFBundleIconFile": "Quilla.icns",
        "DTPlatformName": "macosx",
        "LSMinimumSystemVersion": "15.0",
        "LSApplicationCategoryType": "public.app-category.productivity",
    }
    for key, value in expected.items():
        check(info.get(key) == value, f"Unexpected {key}")
    for key in ("NSMicrophoneUsageDescription", "NSAudioCaptureUsageDescription",
                "NSCalendarsFullAccessUsageDescription"):
        check(info.get(key, "").strip(), f"Missing usage description {key}")
    check((contents / "Resources/Quilla.icns").is_file(), "Missing icon")
    check(b"com.apple.quarantine" not in output("xattr", "-r", app), "Quarantined file")
    binary = contents / "MacOS/Quilla"
    output("lipo", binary, "-verify_arch", "arm64")
    imports = output("nm", "-u", binary)
    for symbol in (b"AVAudioEngine", b"AudioHardwareCreateProcessTap", b"AudioHardwareCreateAggregateDevice"):
        check(symbol in imports, f"Missing recorder dependency: {symbol.decode()}")
    output("codesign", "--verify", "--deep", "--strict", app)
    rights = plistlib.loads(output("codesign", "--display", "--entitlements", "-", "--xml", app),
                            fmt=plistlib.FMT_XML)
    required = {
        "com.apple.security." + name for name in (
            "app-sandbox", "device.microphone", "device.audio-input", "network.client",
            "files.user-selected.read-write", "files.bookmarks.app-scope",
            "personal-information.calendars",
        )
    }
    for name in required:
        check(rights.get(name) is True, f"Missing entitlement: {name}")
    profile = contents / "embedded.provisionprofile"
    if rehearsal:
        check(set(rights) == required and not profile.exists(), "Unexpected rehearsal rights or profile")
    else:
        team = TEAM
        identifier = f"{team}.{bundle}"
        output("codesign", "--verify", "-R", f'=anchor apple generic and certificate leaf[subject.OU] = "{team}"', app)
        check(profile.is_file(), "Mac TestFlight requires an embedded provisioning profile")
        decoded = plistlib.loads(output("security", "cms", "-D", "-i", profile))
        check(decoded.get("TeamIdentifier") == [team], "Wrong provisioning team")
        check(decoded.get("ApplicationIdentifierPrefix") == [team], "Mac app ID prefix must match the team")
        check(decoded["ExpirationDate"] > datetime.now(timezone.utc).replace(tzinfo=None), "Expired provisioning profile")
        for source, entitlements in (("app", rights), ("profile", decoded["Entitlements"])):
            check(entitlements.get("com.apple.application-identifier") == identifier, f"Wrong Mac app ID in the {source}")
            check(entitlements.get("com.apple.developer.team-identifier") == team, f"Wrong team in the {source}")
            check(not entitlements.get("com.apple.security.get-task-allow"), f"Debuggable build in the {source}")
        check("*" not in identifier and rights.get("keychain-access-groups") == [identifier],
              "Expected only the private app Keychain group")
        grants = decoded["Entitlements"].get("keychain-access-groups")
        check(isinstance(grants, list) and all(isinstance(grant, str) for grant in grants)
              and any(grant == identifier or (grant.endswith(".*") and identifier.startswith(grant[:-1]))
                      for grant in grants), "Provisioning profile does not authorize the private Keychain group")
        check("ProvisionedDevices" not in decoded and not decoded.get("ProvisionsAllDevices"),
              "Not an App Store distribution profile")
    print(f"Verified {bundle} {VERSION} ({build}): native arm64, microphone, Core Audio taps and sandbox rights.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Inspect a staged Mac app without launching it.")
    parser.add_argument("app", type=Path)
    parser.add_argument("build")
    parser.add_argument("bundle")
    parser.add_argument("--rehearsal", action="store_true")
    args = parser.parse_args()
    verify(args.app, args.build, args.bundle, args.rehearsal)
