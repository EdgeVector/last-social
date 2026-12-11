#!/bin/bash
# Build the app and its proof bundle for the proof simulator, with the derived
# data path and settings proof.sh uses, so the proof's first `xcodebuild test`
# finds them built. Needs the FFI outputs and ios/build/simulators.

set -euo pipefail

ROOT=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
BUILD="$ROOT/ios/build"
UDID=$(head -n 1 "$BUILD/simulators")
echo "Xcode at $(xcode-select -p)"
xcodebuild build-for-testing \
  -project "$ROOT/ios/LastSocial.xcodeproj" \
  -scheme LastSocial \
  -destination "platform=iOS Simulator,id=$UDID" \
  -destination-timeout 180 \
  -derivedDataPath "$BUILD/DerivedData" \
  CODE_SIGN_STYLE=Manual \
  CODE_SIGN_IDENTITY=- \
  CODE_SIGNING_ALLOWED=YES \
  CODE_SIGNING_REQUIRED=NO \
  -quiet
echo "app built for testing"
