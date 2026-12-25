#!/bin/bash
set -euo pipefail
device="$1"
output="$2"
bundle=com.swarajban.quilla.ios
mkdir -p "$output"
trap 'xcrun simctl terminate "$device" "$bundle" || true; xcrun simctl ui "$device" appearance light' EXIT
for style in light dark; do
  xcrun simctl ui "$device" appearance "$style"
  for scene in recording offline denied library reader drafts review summary shortcut; do
    SIMCTL_CHILD_QUILLA_RENDER="$scene" xcrun simctl launch --terminate-running-process "$device" "$bundle"
    sleep 2
    xcrun simctl io "$device" screenshot "$output/$scene-$style.png"
  done
done
