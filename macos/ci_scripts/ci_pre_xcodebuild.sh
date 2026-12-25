#!/bin/bash
# Xcode Cloud runs this before every xcodebuild action for macos/Quilla.xcodeproj.
set -euo pipefail
cd "$(dirname "$0")"
python=$(xcrun --find python3 2>/dev/null || command -v python3)
exec "$python" -B cloud.py stamp
