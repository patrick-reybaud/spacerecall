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
# Icon Composer document → Assets.car (Liquid Glass icon, macOS 26+) + AppIcon.icns (fallback for macOS 14–25).
xcrun actool "$PWD/Resources/AppIcon.icon" --compile "$PWD/$APP/Contents/Resources" --platform macosx \
  --minimum-deployment-target 14.0 --app-icon AppIcon \
  --output-partial-info-plist "$(mktemp -d)/partial.plist" --output-format human-readable-text >/dev/null  # absolute paths: actool resolves relative ones wrongly
# Declaring both languages makes macOS localise its own strings (alert buttons…) and lists the app
# under System Settings → Language & Region → Applications. The app's texts live in the code (tr("…", "…")).
cp -R Resources/en.lproj Resources/fr.lproj "$APP/Contents/Resources/"
VERSION=$(git describe --tags --always 2>/dev/null || echo 0.3)
SHORT_VERSION=${${VERSION#v}%%-*}
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleLocalizations</key><array><string>en</string><string>fr</string></array>
  <key>CFBundleIdentifier</key><string>local.spacerecall.SpaceRecall</string>
  <key>CFBundleName</key><string>SpaceRecall</string>
  <key>CFBundleDisplayName</key><string>SpaceRecall</string>
  <key>CFBundleExecutable</key><string>SpaceRecall</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleIconName</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${SHORT_VERSION}</string>
  <key>CFBundleVersion</key><string>${VERSION}</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHumanReadableCopyright</key><string>© 2026 Patrick Reybaud, MIT license</string>
</dict></plist>
PLIST
codesign --force --options runtime --sign "$IDENTITY" "$APP"
codesign --verify --verbose=1 "$APP" 2>&1 | tail -1
echo "Built $APP (signed with: $IDENTITY)"
