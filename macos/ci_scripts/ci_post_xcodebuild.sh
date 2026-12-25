#!/bin/bash
# Xcode Cloud runs this after every xcodebuild action, even a failed one. A nonzero exit fails the build.
set -euo pipefail
cd "$(dirname "$0")"
python=$(xcrun --find python3 2>/dev/null || command -v python3)
exec "$python" -B cloud.py verify
