#!/bin/bash
# Archive Last Social for a device, sign it with the team's cloud-managed
# certificates through the App Store Connect API key, and upload it to
# TestFlight. Run after build-xcframework.sh with LAST_SOCIAL_TARGET=device-release.
#
# Needs ASC_KEY_ID, ASC_ISSUER_ID, ASC_PRIVATE_KEY (the .p8 text), APPLE_TEAM_ID,
# and BUILD_NUMBER. The key file lives in a private temporary directory that
# is deleted on exit. Nothing here prints the key.
#
# LAST_SOCIAL_UNSIGNED=1 archives without signing and stops before the
# upload. It needs no key and proves that the device build compiles and links.

set -euo pipefail

ROOT=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
BUILD="$ROOT/ios/build"
if [[ "${LAST_SOCIAL_UNSIGNED:-0}" == "1" ]]; then
  if [[ ! -s "$BUILD/liblastdb_ffi-device.a" ]]; then
    echo "build the device library before the archive"
    exit 1
  fi
  trap 'rm -rf "$BUILD/LastSocial.xcarchive"' EXIT
  xcodebuild archive \
    -project "$ROOT/ios/LastSocial.xcodeproj" \
    -scheme LastSocial \
    -configuration Release \
    -destination 'generic/platform=iOS' \
    -archivePath "$BUILD/LastSocial.xcarchive" \
    -derivedDataPath "$BUILD/DerivedData-device" \
    CODE_SIGNING_ALLOWED=NO \
    CODE_SIGNING_REQUIRED=NO \
    CURRENT_PROJECT_VERSION="${BUILD_NUMBER:-1}"
  APP="$BUILD/LastSocial.xcarchive/Products/Applications/LastSocial.app"
  if [[ ! -x "$APP/LastSocial" ]]; then
    echo "the archive has no app binary"
    exit 1
  fi
  lipo -info "$APP/LastSocial"
  if [[ ! -s "$APP/Assets.car" ]]; then
    echo "the archive has no compiled app icon"
    exit 1
  fi
  echo "unsigned device archive built; nothing uploaded"
  exit 0
fi
for name in ASC_KEY_ID ASC_ISSUER_ID ASC_PRIVATE_KEY APPLE_TEAM_ID BUILD_NUMBER; do
  if [[ -z "${!name:-}" ]]; then
    echo "$name is not set"
    exit 1
  fi
done
if [[ ! "$BUILD_NUMBER" =~ ^[0-9]+$ ]]; then
  echo "BUILD_NUMBER is not a number"
  exit 1
fi
if [[ ! -s "$BUILD/liblastdb_ffi-device.a" ]]; then
  echo "build the device library before the archive"
  exit 1
fi

KEYS=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/asc.XXXXXX")
chmod 700 "$KEYS"
cleanup() {
  rm -rf "$KEYS" "$BUILD/LastSocial.xcarchive" "$BUILD/export"
}
trap cleanup EXIT
KEY_PATH="$KEYS/AuthKey_${ASC_KEY_ID}.p8"
printf '%s\n' "$ASC_PRIVATE_KEY" > "$KEY_PATH"
chmod 600 "$KEY_PATH"
AUTH=(
  -allowProvisioningUpdates
  -authenticationKeyPath "$KEY_PATH"
  -authenticationKeyID "$ASC_KEY_ID"
  -authenticationKeyIssuerID "$ASC_ISSUER_ID"
)

# The archive is not signed. A signed archive makes a new development certificate on every
# release, until the account has no room for another. The export below signs the app once, with
# the team's cloud-managed distribution certificate.
xcodebuild archive \
  -project "$ROOT/ios/LastSocial.xcodeproj" \
  -scheme LastSocial \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  -archivePath "$BUILD/LastSocial.xcarchive" \
  -derivedDataPath "$BUILD/DerivedData-device" \
  DEVELOPMENT_TEAM="$APPLE_TEAM_ID" \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  CURRENT_PROJECT_VERSION="$BUILD_NUMBER"

cat > "$KEYS/ExportOptions.plist" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>upload</string>
  <key>teamID</key><string>${APPLE_TEAM_ID}</string>
  <key>signingStyle</key><string>automatic</string>
  <key>testFlightInternalTestingOnly</key><true/>
  <key>uploadSymbols</key><true/>
  <key>manageAppVersionAndBuildNumber</key><false/>
</dict>
</plist>
EOF

xcodebuild -exportArchive \
  -archivePath "$BUILD/LastSocial.xcarchive" \
  -exportOptionsPlist "$KEYS/ExportOptions.plist" \
  -exportPath "$BUILD/export" \
  "${AUTH[@]}"

echo "uploaded Last Social build $BUILD_NUMBER to TestFlight (internal testers)"
