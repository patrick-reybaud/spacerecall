#!/bin/zsh
# Renders Resources/AppIcon-1024.png (preview for the README and the web page) from the Icon Composer
# document Resources/AppIcon.icon. Edit the icon with Xcode's Icon Composer, then run this script.
# The app itself gets its icon from scripts/build-app.sh (actool), not from this PNG.
set -euo pipefail
cd "$(dirname "$0")/.."
ICTOOL="$(xcode-select -p)/../Applications/Icon Composer.app/Contents/Executables/ictool"
"$ICTOOL" Resources/AppIcon.icon --export-image --output-file Resources/AppIcon-1024.png \
  --platform macOS --rendition ${RENDITION:-Default} --width 1024 --height 1024 --scale 1 --design-generation 27 >/dev/null
echo "Rendered Resources/AppIcon-1024.png"
