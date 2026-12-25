#!/bin/bash
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."

out=${1:?Expected an absolute path for a new output directory}
build=${2:?Expected a positive build number}
bundle=${3-com.swarajban.quilla.ios}
if [[ $# -gt 3 || $out != /* || ! $build =~ ^[1-9][0-9]{0,3}$ ||
      ! $bundle =~ ^[a-zA-Z0-9-]+(\.[a-zA-Z0-9-]+)+$ ||
      $(printf %s "$bundle" | tr '[:upper:]' '[:lower:]') == com.swarajban.quill ]]; then
  echo "Expected a new absolute directory, build 1–9999 and a non-legacy bundle ID." >&2
  exit 1
fi
git diff --quiet HEAD -- macos Sources/quill bin/Quilla.icns Package.resolved Package.swift || {
  echo "Commit Mac source and packaging changes first. Only tracked HEAD files are built." >&2
  exit 1
}
mkdir "$out"
sha=$(git rev-parse HEAD)
echo "$sha" > "$out/commit"
mkdir "$out/source"
git archive "$sha" -- 'Sources/quill/*.swift' Sources/quill/Info.plist bin/Quilla.icns \
  Package.resolved macos | tar -x -C "$out/source"
cd "$out/source"
project=macos/Quilla.xcodeproj
lock=$project/project.xcworkspace/xcshareddata/swiftpm/Package.resolved
cmp Package.resolved "$lock"
archive="$out/Quilla.xcarchive"

xcodebuild -version
xcodebuild -quiet -project "$project" -scheme QuillaMac -configuration Release \
  -destination 'generic/platform=macOS' -onlyUsePackageVersionsFromResolvedFile \
  -derivedDataPath "$out/DerivedData" -archivePath "$archive" \
  CODE_SIGNING_ALLOWED=NO PRODUCT_BUNDLE_IDENTIFIER="$bundle" CURRENT_PROJECT_VERSION="$build" archive
cmp Package.resolved "$lock"
app="$archive/Products/Applications/Quilla.app"
[[ $(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist") == "$bundle" ]]
[[ ! -e "$app/Contents/embedded.provisionprofile" && ! -e "$app/Contents/_CodeSignature" ]]

mkdir "$out/rehearsal"
copy="$out/rehearsal/Quilla.app"
ditto "$app" "$copy"
plutil -remove keychain-access-groups -o "$out/rehearsal/AdHoc.entitlements" macos/Quilla.entitlements
codesign --force --sign - --timestamp=none --options runtime \
  --entitlements "$out/rehearsal/AdHoc.entitlements" "$copy"
python3 macos/ci_scripts/verify.py "$copy" "$build" "$bundle" --rehearsal
pkg="$out/rehearsal/Unsigned.pkg"
productbuild --component "$copy" /Applications "$pkg"
pkgutil --expand-full "$pkg" "$out/rehearsal/expanded"
payload=$(find "$out/rehearsal/expanded" -name Quilla.app -type d)
cmp "$copy/Contents/MacOS/Quilla" "$payload/Contents/MacOS/Quilla"
codesign --verify --deep --strict "$payload"
echo "Rehearsed $sha, $bundle ($build): unsigned archive and local package only."
