#!/bin/sh
# Build quill and package it as ~/Applications/quill.app, signed with the
# stable local identity so TCC grants (mic, Input Monitoring, Accessibility)
# survive rebuilds. Quit the recorder between meetings before upgrading.
set -eu
cd "$(dirname "$0")/.."

swift build -c release

mkdir -p "$HOME/Applications"
stage=$(mktemp -d "$HOME/Applications/.quill.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
trap 'exit 1' HUP INT TERM
APP="$stage/quill.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp bin/Quilla.icns "$APP/Contents/Resources/"
cp .build/release/quill "$APP/Contents/MacOS/quill"
cp Sources/quill/Info.plist "$APP/Contents/Info.plist"
echo "APPL????" > "$APP/Contents/PkgInfo"

test -x "$APP/Contents/MacOS/quill"
if ! codesign --force --sign "quill-local" --identifier com.swarajban.quill "$APP"; then
  echo "codesign failed: unlock the quill-signing keychain and retry" >&2
  exit 1
fi
codesign --verify --deep --strict -R '=identifier "com.swarajban.quill"' "$APP"

exec swift bin/replace-app.swift "$stage" "$HOME/Applications/quill.app" \
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
