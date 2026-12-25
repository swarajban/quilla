"""Headless checks before the cloud archive. Decode failures against the tagged checkout."""
import os
import re
import subprocess
import sys
import tempfile
import time
from pathlib import Path


TEST_CODES = (*range(100, 255), *range(16, 70))


def cases(root):
    for path in sorted((root / "Tests").glob("*/*.swift")):
        text = path.read_text()
        for match in re.finditer(r"@Test\b.*?\bfunc\s+(\w+)", text, re.S):
            yield path.relative_to(root), text.count("\n", 0, match.start()) + 1, match[1]


def decoder(root):
    entries = list(cases(root))
    width = (len(entries) + len(TEST_CODES) - 1) // len(TEST_CODES)
    for index, entry in enumerate(entries):
        yield TEST_CODES[index // width], entry


def failure(root, log):
    log = re.sub(r"\x1b\[[0-9;]*m", "", log)
    issue = re.search(r"Test (?:\w+\.)*(\w+)[^\n]*? (?:recorded an issue|failed after)", log)
    if issue:
        matches = [code for code, (_, _, name) in decoder(root) if name == issue[1]]
        if len(matches) == 1:
            return matches[0]
        return 71
    if re.search(r"unexpected signal|Signal \d+|Fatal error:", log, re.I):
        return 82
    return 83 if "Test run started" in log else 70


def gate(root, scratch):
    deadline = time.monotonic() + 420

    def run(code, *command):
        print(f"Quilla check {code}: {command[0]}", flush=True)
        try:
            result = subprocess.run(command, cwd=root, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                    text=True, errors="replace", timeout=max(0, deadline - time.monotonic()))
        except subprocess.TimeoutExpired:
            sys.exit(80)
        except OSError:
            sys.exit(code)
        print(result.stdout, flush=True)
        if result.returncode:
            status = failure(root, result.stdout) if code == 70 else code
            print(f"error: Quilla pre-archive check {status} failed", file=sys.stderr)
            sys.exit(status)
        return result.stdout

    run(72, "cmp", "Package.resolved", "macos/Quilla.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved")
    log = run(70, "swift", "test", "--only-use-versions-from-resolved-file")
    if not re.search(r"Test run with [1-9]\d* tests? .*passed", log):
        sys.exit(81)
    output = scratch / "test.log"
    output.write_text(log)
    run(73, "bash", ".github/scripts/warnings.sh", output)
    run(74, ".build/debug/quill", "--help")
    if "--background" not in run(74, ".build/debug/quill", "run", "--help"):
        sys.exit(74)
    run(75, "plutil", "-lint", "Sources/quill/Info.plist")
    run(75, "iconutil", "-c", "iconset", "bin/Quilla.icns", "-o", scratch / "Quilla.iconset")
    sync = scratch / "sync"
    run(76, "swiftc", "-swift-version", "6", "Sources/quill/Config.swift", "Sources/quill/MacAccess.swift",
        "Sources/quill/CaptureMarker.swift", "Sources/quill/LibrarySync.swift",
        "Sources/quill/Transcription/Transcript.swift", "Tests/LibrarySyncTests.swift", "-o", sync)
    run(77, sync)
    run(78, sys.executable, "-B", "-m", "unittest", "macos.test_verify", "macos.test_cloud",
        "macos.test_encryption", "macos.test_notes")
    run(79, sys.executable, "-B", "Tests/package_app.py")
    print("Headless checks passed. Skipped interactive windows, renders and GitHub-only Keychain probe.")


if __name__ == "__main__":
    if sys.argv[1:] == ["--codes"]:
        for number, (path, line, name) in decoder(Path.cwd()):
            print(number, f"{path}:{line}", name)
    else:
        checkout = Path(os.environ.get("CI_PRIMARY_REPOSITORY_PATH") or Path(__file__).resolve().parents[2])
        with tempfile.TemporaryDirectory() as directory:
            gate(checkout, Path(directory))
