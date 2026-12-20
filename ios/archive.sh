#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

archive=${1:?Expected an absolute .xcarchive path}
build=${2:?Expected a positive build number}
[[ $archive == /*.xcarchive && $build =~ ^[1-9][0-9]*$ ]] || {
  echo "Invalid archive path or build number." >&2
  exit 1
}

xcodebuild -quiet -project ios/Quilla.xcodeproj -scheme Quilla \
  -configuration Release -destination 'generic/platform=iOS' \
  -derivedDataPath "${archive%.xcarchive}-DerivedData" -archivePath "$archive" \
  CODE_SIGNING_ALLOWED=NO CURRENT_PROJECT_VERSION="$build" archive

app="$archive/Products/Applications/Quilla.app"
[[ -s "$app/Assets.car" && ! -e "$app/embedded.mobileprovision" &&
   $(plutil -extract CFBundleIdentifier raw "$app/Info.plist") == com.swarajban.quilla.ios &&
   $(plutil -extract CFBundleVersion raw "$app/Info.plist") == "$build" &&
   $(plutil -extract CFBundleIcons.CFBundlePrimaryIcon.CFBundleIconName raw "$app/Info.plist") == AppIcon &&
   $(plutil -extract DTPlatformName raw "$app/Info.plist") == iphoneos ]] || {
  echo "Unexpected Quilla archive metadata, icon or provisioning profile." >&2
  exit 1
}
