#!/bin/bash
# Build a Developer ID-signed, notarized StayOn.app for distribution outside the App Store.
# Output: dist/release/StayOn.app and dist/release/StayOn-<version>.zip
# Auth: App Store Connect API key from ~/.appstoreconnect (key_id, issuer_id, private_keys/AuthKey_<id>.p8).
set -euo pipefail
cd "$(dirname "$0")"

ASC="$HOME/.appstoreconnect"
KEY_ID="$(tr -d '[:space:]' < "$ASC/key_id")"
ISSUER="$(tr -d '[:space:]' < "$ASC/issuer_id")"
KEY="$ASC/private_keys/AuthKey_$KEY_ID.p8"
AUTH=(-authenticationKeyPath "$KEY" -authenticationKeyID "$KEY_ID" -authenticationKeyIssuerID "$ISSUER")

OUT="dist/release"
ARCHIVE="$OUT/StayOn.xcarchive"
rm -rf "$OUT"
mkdir -p "$OUT"

xcodebuild -project StayOn.xcodeproj -scheme StayOn -configuration Release \
    -derivedDataPath .build/xcode -archivePath "$ARCHIVE" \
    -allowProvisioningUpdates "${AUTH[@]}" archive

xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportPath "$OUT" \
    -exportOptionsPlist Config/ExportOptionsDeveloperID.plist \
    -allowProvisioningUpdates "${AUTH[@]}"

APP="$OUT/StayOn.app"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
ZIP="$OUT/StayOn-$VERSION.zip"

# Notarize a zip of the app, staple the ticket to the app, then re-zip the stapled app.
ditto -c -k --keepParent "$APP" "$ZIP"
xcrun notarytool submit "$ZIP" --key "$KEY" --key-id "$KEY_ID" --issuer "$ISSUER" --wait
xcrun stapler staple "$APP"
rm "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"

spctl --assess --type execute -vv "$APP"
echo "Release ready: $ZIP"
