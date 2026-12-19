#!/bin/zsh
# Builds Pulse and packs it into a disk image to install it on a Mac: build/Pulse <version> (<build>).dmg
# (the app and a shortcut to Applications, to drag it across). Usage: scripts/make-dmg.sh
#
# The app is signed with this Mac's own certificate, not an Apple Developer ID: on another Mac, macOS blocks
# its first launch (System Settings ▸ Privacy & Security ▸ Open Anyway). The rest (ffmpeg, stem separation)
# is installed by the app's setup assistant.
set -euo pipefail
cd "$(dirname "$0")/.."

scripts/build-app.sh >/dev/null
APP=build/Pulse.app
VERSION="$(defaults read "$(pwd)/$APP/Contents/Info" CFBundleShortVersionString)"
BUILD="$(defaults read "$(pwd)/$APP/Contents/Info" CFBundleVersion)"
DMG="build/Pulse $VERSION ($BUILD).dmg"

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
ditto "$APP" "$STAGE/Pulse.app"
ln -s /Applications "$STAGE/Applications"
cat > "$STAGE/Read Me.txt" <<'EOF'
Pulse — a DJ app for a local music library

Install: drag Pulse onto Applications.

First launch: macOS blocks it the first time (the app is not signed with an Apple Developer ID). Open it
once, then System Settings ▸ Privacy & Security ▸ "Open Anyway".

Then Pulse's setup assistant guides you: choose your music folder (one subfolder per crate), and it installs
what it needs with one click each — the audio decoder (ffmpeg, 55 MB) and the stem separation (about
450 MB, a few minutes). Everything installs for your user account only: no admin password, no Terminal.
Pulse ▸ Setup Assistant… shows it again at any time.

Needs a Mac with Apple silicon, macOS 15 or later, and an internet connection for the setup.
EOF

rm -f "$DMG"
hdiutil create -quiet -volname "Pulse $VERSION" -srcfolder "$STAGE" -fs HFS+ -format ULMO "$DMG"
IDENTITY="Pulse Local Code Signing"
security find-certificate -c "$IDENTITY" >/dev/null 2>&1 && codesign --force --sign "$IDENTITY" "$DMG" >/dev/null 2>&1 || true
echo "$(pwd)/$DMG ($(du -h "$DMG" | cut -f1))"
