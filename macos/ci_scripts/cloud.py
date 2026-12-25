"""Xcode Cloud hooks for QuillaMac. Everything they need lives in ci_scripts, the one
directory Apple guarantees to custom build scripts in every phase of an action."""
import os
import re
import subprocess
import sys
import tempfile
import traceback
from pathlib import Path

import encryption
import notes
import verify
from verify import check

BUNDLE = "com.swarajban.quilla.ios"
VERSION_LINE = re.compile(r"(?m)^CURRENT_PROJECT_VERSION = [0-9]+$")

# Apple's build summary on GitHub shows only "script failed (exited with code N)", so N names the
# failed check. First match wins. 90 is a check without a code yet, 91 an unexpected error.
CODES = (
    (10, "xcodebuild archive failed"), (11, "CI_BUILD_NUMBER"), (12, "Unexpected CI_BUNDLE_ID"),
    (14, "Missing Quilla.xcconfig"), (15, "exactly one CURRENT_PROJECT_VERSION"),
    (18, "names no App Store export"), (19, "App Store export does not exist"),
    (21, "more than one installer package"), (22, "Installer signature check failed"),
    (23, "Installer is not anchored to Apple"), (24, "not signed for the Mac App Store"),
    (25, "Installer is signed by the wrong team"), (26, "pkgutil --expand-full check failed"),
    (27, "exactly one Quilla.app in the installer"), (28, "holds an app but no installer"),
    (29, "holds no installer package"),
    (30, "Unexpected CFBundleIdentifier"), (31, "Unexpected CFBundleVersion"),
    (32, "Unexpected CFBundleShortVersionString"), (33, "Unexpected "), (34, "Missing usage description"), (35, "Missing icon"),
    (36, "xattr|Quarantined"), (37, "lipo"), (38, "nm -u check failed"), (39, "Missing recorder dependency"),
    (40, "codesign --verify --deep"), (41, "codesign --display"), (42, "Missing entitlement"),
    (43, "codesign --verify -R"), (44, "requires an embedded provisioning profile"), (45, "security "),
    (46, "Wrong provisioning team"), (47, "app ID prefix"), (48, "Expired provisioning profile"),
    (49, "Wrong Mac app ID in the app"), (50, "Wrong Mac app ID in the profile"), (51, "Wrong team in the app"),
    (52, "Wrong team in the profile"), (53, "Debuggable build"), (54, "only the private app Keychain group"),
    (55, "does not authorize the private Keychain group"), (56, "Not an App Store distribution profile"),
    (60, "Missing Info.plist"), (61, "Missing main executable"), (62, "Embedded code"), (63, "otool"),
    (64, "No linked libraries"), (65, "outside the operating system"), (66, "No imported symbols"),
    (67, "Encryption surface changed"), (68, "its own cryptography"), (69, "Sources import|Missing source directory"),
)


def build_number(environment):
    build = environment.get("CI_BUILD_NUMBER", "")
    check(re.fullmatch(r"[1-9][0-9]*", build), "Expected a positive integer CI_BUILD_NUMBER")
    return build


def stamp(environment):
    """Give this archive Xcode Cloud's increasing build number before xcodebuild reads the project."""
    build = build_number(environment)
    roots = [Path(__file__).resolve().parent.parent]
    if environment.get("CI_PRIMARY_REPOSITORY_PATH"):
        roots.insert(0, Path(environment["CI_PRIMARY_REPOSITORY_PATH"]) / "macos")
    configs = [root / "Quilla.xcconfig" for root in roots if (root / "Quilla.xcconfig").is_file()]
    check(configs, "Missing Quilla.xcconfig")
    text, count = VERSION_LINE.subn(f"CURRENT_PROJECT_VERSION = {build}", configs[0].read_text())
    check(count == 1, "Expected exactly one CURRENT_PROJECT_VERSION line")
    configs[0].write_text(text)
    print(f"Stamped build {build}.")


def installer(package):
    """Require an Apple-issued Mac App Store installer signature from Quilla's team."""
    result = subprocess.run(["pkgutil", "--check-signature", package], capture_output=True, text=True)
    lines = [line.strip() for line in result.stdout.splitlines()]
    status = [line for line in lines if line.startswith("Status:")]
    chain = [line.split(". ", 1)[1] for line in lines if re.match(r"[0-9]+\. ", line)]
    check(result.returncode == 0 and len(status) == 1 and status[0].startswith("Status: signed")
          and not re.search(r"untrusted|expired|revoked|invalid", status[0]), "Installer signature check failed")
    check(len(chain) >= 2 and chain[-1] == "Apple Root CA", "Installer is not anchored to Apple")
    check("Installer" in chain[0] and "Developer ID" not in chain[0],
          "Installer is not signed for the Mac App Store")
    check(chain[0].endswith(f" ({verify.TEAM})"), "Installer is signed by the wrong team")


def describe(root):
    """List names and sizes only, so one failed cloud build shows the layout Apple produced."""
    try:
        entries = [root] if root.is_file() else sorted(path for path in root.rglob("*")
                                                      if len(path.relative_to(root).parts) <= 2)
        for path in entries[:40]:
            kind = "directory" if path.is_dir() else f"{path.lstat().st_size} bytes"
            print(f"  {path.name if path == root else path.relative_to(root)} ({kind})")
    except OSError:
        print("  (could not list the export)")


def exported(environment):
    """Verify the installer and app Apple signed for TestFlight, without launching either,
    and inventory the encryption that exact app can reach."""
    action = environment.get("CI_XCODEBUILD_ACTION")
    if action != "archive":
        print(f"Nothing to verify for the {action or 'unknown'} action.")
        return
    check(environment.get("CI_XCODEBUILD_EXIT_CODE") == "0", "xcodebuild archive failed: no export to verify")
    build = build_number(environment)
    # CI_TEAM_ID is not checked: a real build showed it is not the signing team ID the certificates
    # carry. The team is verified on the signed installer, app and profile below.
    check((environment.get("CI_BUNDLE_ID") or BUNDLE) == BUNDLE, "Unexpected CI_BUNDLE_ID")
    location = environment.get("CI_APP_STORE_SIGNED_APP_PATH", "")
    root = Path(location)
    check(location, "CI_APP_STORE_SIGNED_APP_PATH names no App Store export")
    check(root.exists(), "The App Store export does not exist")
    print("App Store export:")
    describe(root)
    found = [root] if root.is_file() else sorted(root.rglob("*.pkg"))
    packages = [path for path in found if path.suffix == ".pkg" and path.is_file()]
    apps = root.suffix == ".app" or (root.is_dir() and any(root.rglob("*.app")))
    check(packages or not apps, "The App Store export holds an app but no installer package")
    check(packages, "The App Store export holds no installer package")
    check(len(packages) == 1, "The App Store export holds more than one installer package")
    installer(packages[0])
    with tempfile.TemporaryDirectory() as scratch:
        expanded = Path(scratch) / "expanded"
        verify.output("pkgutil", "--expand-full", packages[0], expanded)
        apps = [path for path in expanded.rglob("*.app")
                if not any(parent.suffix == ".app" for parent in path.relative_to(expanded).parents)]
        check(len(apps) == 1 and apps[0].name == "Quilla.app" and apps[0].is_dir(),
              "Expected exactly one Quilla.app in the installer")
        verify.verify(apps[0], build, BUNDLE, rehearsal=False)
        encryption.inventory(apps[0], [])
    print(f"Verified Apple's App Store export of {environment.get('CI_COMMIT', 'this commit')} as build {build}.")
    written = notes.write(environment, verify.VERSION)
    print(f"Wrote {len(written)} characters of tester notes." if written else "Tester notes were not written.")


def code(message):
    return next((number for number, pattern in CODES if re.search(pattern, message)), 90)


def main(arguments, environment):
    check(len(arguments) == 1 and arguments[0] in ("stamp", "verify"), "Expected stamp or verify")
    try:
        (stamp if arguments[0] == "stamp" else exported)(environment)
    except SystemExit as failure:
        message = str(failure.code)
        print(f"error: Quilla cloud check {code(message)}: {message}", file=sys.stderr)
        raise SystemExit(code(message))
    except Exception:
        traceback.print_exc()
        print("error: Quilla cloud check 91: unexpected failure", file=sys.stderr)
        raise SystemExit(91)


if __name__ == "__main__":
    main(sys.argv[1:], os.environ)
