#!/bin/zsh
# Builds native/build/Pulse.app (release, ad-hoc signed). Usage: scripts/build-app.sh [--open]
set -euo pipefail
cd "$(dirname "$0")/.."

# ONNX Runtime and the Beat This! model are not in the repository: fetched once
[[ -f Vendor/onnxruntime/lib/libonnxruntime.1.31.1.dylib && -f Vendor/beat-this/beat-this.onnx ]] || scripts/fetch-deps.sh

swift build -c release --product Pulse
BIN="$(swift build -c release --product Pulse --show-bin-path)/Pulse"

APP=build/Pulse.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Pulse"
# app icon (scripts/make-icon.swift draws it)
[[ -f Resources/AppIcon.icns ]] || swift scripts/make-icon.swift Resources >/dev/null
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
# stem separation helper + its one-time setup (used for new tracks)
cp tools/pulse_stems.py scripts/setup-stems.sh "$APP/Contents/Resources/"
cp Resources/Credits.rtf "$APP/Contents/Resources/"
# native analysis of new tracks: Beat This! model + ONNX Runtime (opened by path at run time)
mkdir -p "$APP/Contents/Frameworks"
cp Vendor/onnxruntime/lib/libonnxruntime.1.31.1.dylib "$APP/Contents/Frameworks/"
cp Vendor/beat-this/beat-this.onnx "$APP/Contents/Resources/"
VERSION=1.0.1 # shown in About and the disk image name
BUILD_NUMBER="$(date +%Y%m%d.%H%M)"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>Pulse</string>
    <key>CFBundleDisplayName</key><string>Pulse</string>
    <key>CFBundleIdentifier</key><string>local.pulse.dj</string>
    <key>CFBundleExecutable</key><string>Pulse</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleIconName</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
    <key>NSHumanReadableCopyright</key><string>Pulse DJ · built on this Mac</string>
    <key>LSMinimumSystemVersion</key><string>15.0</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.music</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
</dict>
</plist>
PLIST

# one stable identity (scripts/make-signing-cert.sh) keeps macOS privacy answers across rebuilds;
# ad-hoc otherwise
IDENTITY="Pulse Local Code Signing"
SIGN="-"
security find-certificate -c "$IDENTITY" >/dev/null 2>&1 && SIGN="$IDENTITY"
codesign --force --sign "$SIGN" "$APP/Contents/Frameworks/libonnxruntime.1.31.1.dylib" >/dev/null 2>&1
codesign --force --sign "$SIGN" "$APP" >/dev/null
# Finder / Dock pick up the new icon
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP" >/dev/null 2>&1 || true
echo "built $(pwd)/$APP"
[[ "${1:-}" == "--open" ]] && open "$APP"
exit 0
