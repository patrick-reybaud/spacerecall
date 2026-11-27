#!/bin/zsh
# Builds dist/SpaceRecall.app (menu bar app, LSUIElement) and signs it.
# A stable signing identity keeps the Accessibility permission across rebuilds;
# ad-hoc signing ("-") works but macOS asks for the permission again after each build.
#   SIGN_IDENTITY="My Cert" scripts/build-app.sh      CONFIG=debug scripts/build-app.sh
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG=${CONFIG:-release}
IDENTITY=${SIGN_IDENTITY:-}
if [[ -z "$IDENTITY" ]]; then
  IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Sp3ctra Dev/ {print $2; exit}')
  [[ -z "$IDENTITY" ]] && IDENTITY="-"
fi

swift build -c "$CONFIG" --product SpaceRecall
BIN=$(swift build -c "$CONFIG" --show-bin-path)/SpaceRecall

APP=dist/SpaceRecall.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/SpaceRecall"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"   # regenerate with: swift scripts/make-icon.swift
VERSION=$(git describe --tags --always 2>/dev/null || echo 0.1)
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>local.spacerecall.SpaceRecall</string>
  <key>CFBundleName</key><string>SpaceRecall</string>
  <key>CFBundleDisplayName</key><string>SpaceRecall</string>
  <key>CFBundleExecutable</key><string>SpaceRecall</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1</string>
  <key>CFBundleVersion</key><string>${VERSION}</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHumanReadableCopyright</key><string>© 2026 Patrick Reybaud, licence MIT</string>
</dict></plist>
PLIST
codesign --force --options runtime --sign "$IDENTITY" "$APP"
codesign --verify --verbose=1 "$APP" 2>&1 | tail -1
echo "Built $APP (signed with: $IDENTITY)"
