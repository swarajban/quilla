"""Xcode Cloud hooks for QuillaMac. Everything they need lives in ci_scripts, the one
directory Apple guarantees to custom build scripts in every phase of an action."""
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

import encryption
import notes
import verify
from verify import check

BUNDLE = "com.swarajban.quilla.ios"
VERSION_LINE = re.compile(r"(?m)^CURRENT_PROJECT_VERSION = [0-9]+$")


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
    for name, expected in (("CI_BUNDLE_ID", BUNDLE), ("CI_TEAM_ID", verify.TEAM)):
        check((environment.get(name) or expected) == expected, f"Unexpected {name}")
    location = environment.get("CI_APP_STORE_SIGNED_APP_PATH", "")
    root = Path(location)
    check(location and root.exists(), "Xcode Cloud produced no App Store export")
    print("App Store export:")
    describe(root)
    packages = [root] if root.is_file() else sorted(root.rglob("*.pkg"))
    check(len(packages) == 1 and packages[0].suffix == ".pkg" and packages[0].is_file(),
          "Expected exactly one installer package in the App Store export")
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


if __name__ == "__main__":
    check(len(sys.argv) == 2 and sys.argv[1] in ("stamp", "verify"), "Expected stamp or verify")
    (stamp if sys.argv[1] == "stamp" else exported)(os.environ)
