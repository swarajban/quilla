"""Tester notes for a TestFlight build, written from the pull requests merged since the last one.

Xcode Cloud reads TestFlight/WhatToTest.<locale>.txt beside the project when a workflow distributes
to TestFlight. Nothing here turns distribution on, and a failure here never fails a build."""
import re
import subprocess
from pathlib import Path

LIMIT = 4000  # TestFlight's "What to Test" field
TAGS = "quilla-mac-build-*"
MERGE = re.compile(r"Merge pull request #([0-9]+) from \S+")


def git(repository, *arguments):
    result = subprocess.run(["git", "-C", str(repository), *arguments], capture_output=True, text=True, timeout=120)
    if result.returncode:
        raise RuntimeError(f"git {arguments[0]} failed")
    return result.stdout


def merged(repository, fallback=15):
    """Titles of pull requests merged into this build since the previous build tag, newest first."""
    try:
        previous = git(repository, "describe", "--tags", "--abbrev=0", "--match", TAGS, "HEAD^").strip()
        span = [f"{previous}..HEAD"]
    except RuntimeError:
        previous, span = None, [f"-{fallback}", "HEAD"]
    log = git(repository, "log", "--first-parent", "--merges", "--format=%s%x1f%b%x1e", *span)
    changes = []
    for entry in log.split("\x1e"):
        subject, _, body = entry.strip().partition("\x1f")
        match = MERGE.fullmatch(subject.strip())
        title = next((line.strip() for line in body.splitlines() if line.strip()), "")
        if match and title:
            changes.append(f"{title} (#{match.group(1)})")
    return previous, changes


def compose(version, build, commit, previous, changes):
    lines = [f"Quilla for Mac {version} ({build}), built from {commit[:7] or 'an unknown commit'}.", ""]
    if changes:
        lines.append(f"Changes since {previous}:" if previous else "Recent changes:")
    else:
        lines.append("No merged pull requests were found for this build.")
    text = "\n".join(lines)
    for index, change in enumerate(changes):
        rest = len(changes) - index
        more = f"\n…and {rest} more." if rest > 1 else ""
        line = f"\n• {change}"
        if len(text) + len(line) + (len(more) if rest > 1 else 0) > LIMIT:
            return text + f"\n…and {rest} more."
        text += line
    return text


def write(environment, version, repository=None, folder=None):
    """Best effort: returns the text written, or None when the notes could not be written."""
    here = Path(__file__).resolve().parent
    build, commit = environment.get("CI_BUILD_NUMBER", "?"), environment.get("CI_COMMIT", "")
    try:
        repository = repository or here
        try:
            git(repository, "fetch", "--quiet", "--tags", "--deepen", "500")
        except Exception:  # a shallow or offline checkout still has its own history
            pass
        previous, changes = merged(repository)
    except Exception:  # notes are optional; a verified build must not fail over them
        previous, changes = None, []
    try:
        folder = folder or here.parent / "TestFlight"
        folder.mkdir(exist_ok=True)
        text = compose(version, build, commit, previous, changes)
        (folder / "WhatToTest.en-US.txt").write_text(text + "\n", encoding="utf-8")
        return text
    except Exception:
        return None
