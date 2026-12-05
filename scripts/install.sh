#!/bin/bash
# Builds Files.app and installs it to ~/Applications.
# Pass --no-install to only build into ./build.
set -euo pipefail
cd "$(dirname "$0")/.."

IDENTITY="${SIGN_IDENTITY:-MMGA Local Signing}"
if ! security find-identity -v -p codesigning | grep -q "$IDENTITY"; then
    IDENTITY="-"
fi

swift build -c release

APP=build/Files.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp .build/release/Files "$APP/Contents/MacOS/"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>org.mmga.Files</string>
    <key>CFBundleName</key><string>Files</string>
    <key>CFBundleExecutable</key><string>Files</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>0.8</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSDesktopFolderUsageDescription</key><string>Files needs access to show your Desktop folder.</string>
    <key>NSDocumentsFolderUsageDescription</key><string>Files needs access to show your Documents folder.</string>
    <key>NSDownloadsFolderUsageDescription</key><string>Files needs access to show your Downloads folder.</string>
    <key>NSRemovableVolumesUsageDescription</key><string>Files needs access to show removable volumes.</string>
    <key>NSNetworkVolumesUsageDescription</key><string>Files needs access to show network volumes.</string>
</dict>
</plist>
PLIST
codesign --force --sign "$IDENTITY" "$APP"

[[ "${1:-}" == "--no-install" ]] && { echo "Built $APP"; exit 0; }

pkill -x Files 2>/dev/null || true
mkdir -p ~/Applications
rm -rf ~/Applications/Files.app
cp -R "$APP" ~/Applications/
open ~/Applications/Files.app
echo "Installed ~/Applications/Files.app"
