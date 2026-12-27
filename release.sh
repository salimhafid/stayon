#!/bin/bash
# Build a Developer ID-signed, notarized StayOn.app for distribution outside the App Store.
# Usage: ./release.sh [--publish]
#   --publish  also create GitHub release v<version>, which installed copies update to
# Output: dist/release/StayOn.app and dist/release/StayOn-<version>.zip
# Signing: cloud-managed Developer ID via the account signed in to Xcode (the Account Holder); API keys are not allowed to.
# Notarization: submitted through the same Xcode account.
set -euo pipefail
cd "$(dirname "$0")"

PUBLISH=0
if [[ "${1:-}" == "--publish" ]]; then
    PUBLISH=1
    # Release exactly what is on GitHub, and only once per version.
    [[ -z "$(git status --porcelain)" ]] || { echo "Commit your changes first." >&2; exit 1; }
    git fetch -q origin main
    [[ "$(git rev-parse HEAD)" == "$(git rev-parse origin/main)" ]] || { echo "Push to main first." >&2; exit 1; }
    TAG="v$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist)"
    if gh release view "$TAG" -R salimhafid/stayon >/dev/null 2>&1; then
        echo "$TAG is already released; raise the version first." >&2; exit 1
    fi
fi

OUT="dist/release"
ARCHIVE="$OUT/StayOn.xcarchive"
rm -rf "$OUT"
mkdir -p "$OUT"

xcodebuild -project StayOn.xcodeproj -scheme StayOn -configuration Release \
    -derivedDataPath .build/xcode -archivePath "$ARCHIVE" \
    -allowProvisioningUpdates archive

xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportPath "$OUT" \
    -exportOptionsPlist Config/ExportOptionsDeveloperID.plist \
    -allowProvisioningUpdates

APP="$OUT/StayOn.app"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
ZIP="$OUT/StayOn-$VERSION.zip"

# Upload the archive to Apple's notary service, then export the stapled app once it is approved.
UPLOAD_OPTIONS="$OUT/ExportOptionsUpload.plist"
cp Config/ExportOptionsDeveloperID.plist "$UPLOAD_OPTIONS"
/usr/libexec/PlistBuddy -c 'Add :destination string upload' "$UPLOAD_OPTIONS"
xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportPath "$OUT/upload" \
    -exportOptionsPlist "$UPLOAD_OPTIONS" -allowProvisioningUpdates

NOTARIZED="$OUT/notarized"
for attempt in $(seq 1 60); do
    if xcodebuild -exportNotarizedApp -archivePath "$ARCHIVE" -exportPath "$NOTARIZED" >"$OUT/notarize.log" 2>&1; then break; fi
    if [[ "$attempt" == 60 ]]; then cat "$OUT/notarize.log" >&2; echo "Notarization did not finish." >&2; exit 1; fi
    echo "Waiting for notarization…"
    sleep 15
done
rm -rf "$APP"
mv "$NOTARIZED/StayOn.app" "$APP"
xcrun stapler validate "$APP"
ditto -c -k --keepParent "$APP" "$ZIP"

spctl --assess --type execute -vv "$APP"
echo "Release ready: $ZIP"

if [[ "$PUBLISH" == 1 ]]; then
    gh release create "$TAG" "$ZIP" -R salimhafid/stayon --target "$(git rev-parse HEAD)" --title "StayOn $VERSION" --generate-notes
fi
