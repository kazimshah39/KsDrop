#!/bin/bash
# Builds, signs, notarizes, and packages KsDrop as a distributable DMG.
# See CONTRIBUTING.md for certificate and notarization setup.
set -euo pipefail
cd "$(dirname "$0")/.."

check_build() {
  local app="$1" binary arch minimum
  for binary in "$app/Contents/MacOS/KsDrop" \
    "$app/Contents/PlugIns/KsDropShare.appex/Contents/MacOS/KsDropShare"; do
    arch="$(xcrun lipo -archs "$binary")" || return 1
    minimum="$(xcrun vtool -show-build "$binary" | awk '$1 == "minos" { print $2 }')" || return 1
    if [[ "$arch" != arm64 || "$minimum" != 27.0 ]]; then
      echo "Expected arm64 only and macOS 27.0 in $binary; found $arch and $minimum." >&2
      return 1
    fi
    echo "$binary: $arch, macOS $minimum"
  done
}

if [[ "$#" = 2 && "$1" = --check-build ]]; then
  check_build "$2"
  exit
fi
if [[ "$#" != 0 ]]; then
  echo "Usage: $0 [--check-build PATH/TO/KsDrop.app]" >&2
  exit 1
fi

SDK_VERSION="$(xcrun --sdk macosx --show-sdk-version)"
SDK_MAJOR="${SDK_VERSION%%.*}"
if ! [[ "$SDK_MAJOR" =~ ^[0-9]+$ ]] || (( SDK_MAJOR < 27 )); then
  echo "A macOS 27 or later SDK (Xcode 27+) is required; found macOS SDK $SDK_VERSION." >&2
  exit 1
fi

TEAM_ID="${TEAM_ID:?Set TEAM_ID to your Apple Developer Team ID}"
if ! [[ "$TEAM_ID" =~ ^[A-Z0-9]{10}$ ]]; then
  echo "TEAM_ID must be a 10-character Apple Developer Team ID." >&2
  exit 1
fi
SIGN_IDENTITY="${SIGN_IDENTITY:-Developer ID Application}"
KEYCHAIN_PROFILE="${KEYCHAIN_PROFILE:-ksdrop-notarization}"

setting() { awk -F '"' -v key="$1" '$1 ~ "^[[:space:]]*" key ": " { print $2; exit }' project.yml; }
VERSION="${VERSION:-$(setting MARKETING_VERSION)}"
BUILD="$(setting CURRENT_PROJECT_VERSION)"
if ! [[ "$VERSION" =~ ^[0-9]+[.][0-9]+[.][0-9]+$ && "$BUILD" =~ ^[0-9]+$ ]]; then
  echo "Invalid release version ($VERSION) or build ($BUILD); check project.yml." >&2
  exit 1
fi

# Stage the release without deleting or replacing past artifacts on failure.
mkdir -p dist
WORK="$(mktemp -d "$PWD/dist/.release.XXXXXXXX")"
trap 'rm -rf "$WORK"' EXIT
ARCHIVE="$WORK/KsDrop.xcarchive"
EXPORT="$WORK/export"
APP="$EXPORT/KsDrop.app"
DMG_NAME="KsDrop-$VERSION.dmg"
DMG="$WORK/$DMG_NAME"
DMG_ROOT="$WORK/dmg-root"
EXPORT_PLIST="$WORK/ExportOptions.plist"

echo "==> Regenerating Xcode project"
xcodegen generate

echo "==> Archiving KsDrop $VERSION ($BUILD)"
# Strip embedded home paths from C dependencies in the shipped binary.
xcodebuild archive \
  -project KsDrop.xcodeproj \
  -scheme KsDrop \
  -configuration Release \
  -archivePath "$ARCHIVE" \
  CODE_SIGN_STYLE=Manual \
  CODE_SIGN_IDENTITY="$SIGN_IDENTITY" \
  DEVELOPMENT_TEAM="$TEAM_ID" \
  MARKETING_VERSION="$VERSION" \
  OTHER_CFLAGS="\$(inherited) -ffile-prefix-map=$HOME=/build"

/usr/libexec/PlistBuddy \
  -c 'Add :method string developer-id' \
  -c "Add :teamID string $TEAM_ID" \
  -c 'Add :signingStyle string manual' \
  -c "Add :signingCertificate string $SIGN_IDENTITY" "$EXPORT_PLIST"

echo "==> Exporting"
xcodebuild -exportArchive \
  -archivePath "$ARCHIVE" \
  -exportPath "$EXPORT" \
  -exportOptionsPlist "$EXPORT_PLIST"
check_build "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"

echo "==> Notarizing app"
ditto -c -k --keepParent "$APP" "$WORK/KsDrop.zip"
xcrun notarytool submit "$WORK/KsDrop.zip" --keychain-profile "$KEYCHAIN_PROFILE" --wait
xcrun stapler staple "$APP"
xcrun stapler validate "$APP"

echo "==> Building DMG"
mkdir "$DMG_ROOT"
ditto "$APP" "$DMG_ROOT/KsDrop.app"
ln -s /Applications "$DMG_ROOT/Applications"
hdiutil create -volname KsDrop -srcfolder "$DMG_ROOT" -format UDZO "$DMG"

echo "==> Signing, notarizing, and stapling DMG"
codesign --sign "$SIGN_IDENTITY" --timestamp "$DMG"
xcrun notarytool submit "$DMG" --keychain-profile "$KEYCHAIN_PROFILE" --wait
xcrun stapler staple "$DMG"
xcrun stapler validate "$DMG"
codesign --verify --verbose=2 "$DMG"

echo "==> Verifying Gatekeeper acceptance"
spctl --assess --verbose=2 --type execute "$APP"
spctl --assess --verbose=2 --type open --context context:primary-signature "$DMG"

mv -f "$DMG" "dist/$DMG_NAME"
echo "==> Done: dist/$DMG_NAME"
