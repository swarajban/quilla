#!/bin/sh
# Build quill and package it as ~/Applications/quill.app, signed with the
# stable local identity so TCC grants (mic, Input Monitoring, Accessibility)
# survive rebuilds. Re-run after every change; then restart the agent:
#   launchctl kickstart -k gui/$(id -u)/com.swarajban.quill
# When the code hash changes, the first launch can die with
# OS_REASON_CODESIGNING (the job has a managed LWCR pinning the cdhash);
# launchd retries 10s later and that launch sticks.
set -e
cd "$(dirname "$0")/.."

swift build -c release

APP="$HOME/Applications/quill.app"
mkdir -p "$APP/Contents/MacOS"
cp .build/release/quill "$APP/Contents/MacOS/quill"
cp Sources/quill/Info.plist "$APP/Contents/Info.plist"
echo "APPL????" > "$APP/Contents/PkgInfo"

# Sign with the stable local identity so TCC grants survive rebuilds.
# Identity: quill-local, a self-signed code-signing cert in the login keychain.
if ! codesign --force --sign "quill-local" --identifier com.swarajban.quill "$APP"; then
  echo "codesign failed: is the quill-local identity in an unlocked keychain? (security find-identity -p codesigning)" >&2
  exit 1
fi

# Register with LaunchServices so UNUserNotificationCenter and TCC see the bundle.
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP"

echo "✓ packaged $APP"
