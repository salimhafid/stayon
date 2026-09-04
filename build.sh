#!/bin/bash
# Build StayOn.app. Usage: ./build.sh [--install]
#   --install  quit any running copy, install to /Applications (or ~/Applications), and launch
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release

APP="dist/StayOn.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp ".build/release/StayOn" "$APP/Contents/MacOS/StayOn"
cp "Resources/Info.plist" "$APP/Contents/Info.plist"
cp "Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
# Icon key only in the assembled bundle — the Xcode/MAS build gets its icon
# from the asset catalog instead.
/usr/libexec/PlistBuddy -c "Add :CFBundleIconFile string AppIcon" "$APP/Contents/Info.plist"
codesign --force --sign - "$APP"
echo "Built $APP"

if [[ "${1:-}" == "--install" ]]; then
    DEST="/Applications"
    [[ -w "$DEST" ]] || DEST="$HOME/Applications"
    mkdir -p "$DEST"
    pkill -x StayOn 2>/dev/null || true
    sleep 1
    rm -rf "$DEST/StayOn.app"
    cp -R "$APP" "$DEST/StayOn.app"
    open "$DEST/StayOn.app"
    echo "Installed and launched $DEST/StayOn.app"
fi
