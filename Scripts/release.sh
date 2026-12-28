#!/usr/bin/env bash
# Builds a distributable SwiftNVR.app and a drag-to-Applications DMG.
#
# Local / ad-hoc build (no Developer account needed):
#   Scripts/release.sh
#
# Developer ID signed + notarized build:
#   SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" \
#   TEAM_ID="TEAMID" NOTARY_PROFILE="swiftnvr-notary" \
#   Scripts/release.sh
#
# One-time notarization profile setup:
#   xcrun notarytool store-credentials "swiftnvr-notary" \
#     --apple-id you@example.com --team-id TEAMID --password app-specific-password

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

APP_NAME="SwiftNVR"
# Default to the project's MARKETING_VERSION so the DMG name matches the app.
VERSION="${VERSION:-$(sed -n 's/.*MARKETING_VERSION: "\(.*\)"/\1/p' "$ROOT/project.yml" | head -1)}"
VERSION="${VERSION:-1.0.0}"
BUILD_DIR="$ROOT/build"
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
TEAM_ID="${TEAM_ID:-}"
NOTARY_PROFILE="${NOTARY_PROFILE:-}"

echo "==> Generating Xcode project"
xcodegen generate

rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR"

if [ "$SIGN_IDENTITY" = "-" ]; then
    echo "==> Release build (ad-hoc signed)"
    xcodebuild \
        -project SwiftNVR.xcodeproj \
        -scheme SwiftNVR \
        -configuration Release \
        -derivedDataPath "$BUILD_DIR/DerivedData" \
        -destination 'platform=macOS' \
        CODE_SIGN_STYLE=Manual \
        CODE_SIGN_IDENTITY="-" \
        DEVELOPMENT_TEAM="" \
        build
    APP="$BUILD_DIR/DerivedData/Build/Products/Release/$APP_NAME.app"
else
    echo "==> Archive + Developer ID export ($SIGN_IDENTITY)"
    xcodebuild \
        -project SwiftNVR.xcodeproj \
        -scheme SwiftNVR \
        -configuration Release \
        -derivedDataPath "$BUILD_DIR/DerivedData" \
        -archivePath "$BUILD_DIR/$APP_NAME.xcarchive" \
        -destination 'platform=macOS' \
        CODE_SIGN_STYLE=Manual \
        CODE_SIGN_IDENTITY="$SIGN_IDENTITY" \
        DEVELOPMENT_TEAM="$TEAM_ID" \
        OTHER_CODE_SIGN_FLAGS="--timestamp" \
        archive

    cat > "$BUILD_DIR/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key><string>developer-id</string>
    <key>signingStyle</key><string>manual</string>
    <key>signingCertificate</key><string>$SIGN_IDENTITY</string>
    <key>teamID</key><string>$TEAM_ID</string>
</dict>
</plist>
PLIST

    xcodebuild -exportArchive \
        -archivePath "$BUILD_DIR/$APP_NAME.xcarchive" \
        -exportPath "$BUILD_DIR/export" \
        -exportOptionsPlist "$BUILD_DIR/ExportOptions.plist"
    APP="$BUILD_DIR/export/$APP_NAME.app"

    if [ -n "$NOTARY_PROFILE" ]; then
        echo "==> Notarizing app"
        ditto -c -k --keepParent "$APP" "$BUILD_DIR/$APP_NAME-notarize.zip"
        xcrun notarytool submit "$BUILD_DIR/$APP_NAME-notarize.zip" \
            --keychain-profile "$NOTARY_PROFILE" --wait
        xcrun stapler staple "$APP"
    fi
fi

if [ ! -d "$APP" ]; then
    echo "error: built app not found at $APP" >&2
    exit 1
fi

echo "==> Verifying signature"
codesign --verify --deep --strict --verbose=2 "$APP" || true

echo "==> Creating DMG"
STAGE="$BUILD_DIR/dmg"
rm -rf "$STAGE"
mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
DMG="$BUILD_DIR/$APP_NAME-$VERSION.dmg"
hdiutil create \
    -volname "$APP_NAME" \
    -srcfolder "$STAGE" \
    -ov -format UDZO \
    "$DMG"

if [ "$SIGN_IDENTITY" != "-" ]; then
    codesign --force --sign "$SIGN_IDENTITY" --timestamp "$DMG"
    if [ -n "$NOTARY_PROFILE" ]; then
        echo "==> Notarizing DMG"
        xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
        xcrun stapler staple "$DMG"
    fi
fi

# SHA-256 for the in-app update checker to verify downloads before installing.
echo "==> Writing checksum"
(cd "$BUILD_DIR" && shasum -a 256 "$APP_NAME-$VERSION.dmg" > "$APP_NAME-$VERSION.dmg.sha256")

echo "Done: $DMG (+ $APP_NAME-$VERSION.dmg.sha256)"
