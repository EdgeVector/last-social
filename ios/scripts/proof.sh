#!/bin/bash
# Two fresh simulators. Each opens its own node. The recovery phrase is never printed.

set -euo pipefail

ROOT=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
BUILD="$ROOT/ios/build"
LIB="$BUILD/liblastdb_ffi-sim.a"
if [[ ! -s "$LIB" ]]; then
  echo "build the XCFramework before the proof"
  exit 1
fi

if grep -nE 'pairingImport\(' "$ROOT/ios/LastSocial/"*.swift; then
  echo "the app calls pairing import"
  exit 1
fi
if grep -n 'Data(contentsOf:' "$ROOT/ios/LastSocial/"*.swift; then
  echo "the app reads a file that may be the seed"
  exit 1
fi

RUNTIME=$(xcrun simctl list runtimes -j | python3 -c '
import json, sys
data = json.load(sys.stdin)
rows = [row for row in data.get("runtimes", []) if row.get("isAvailable") and "iOS" in row.get("name", "")]
if not rows:
    raise SystemExit("no iOS simulator runtime")
def version(row):
    parts = []
    for piece in row.get("version", "0").split("."):
        parts.append(int(piece) if piece.isdigit() else 0)
    return parts
rows.sort(key=version)
print(rows[-1]["identifier"])
')
DEVICE=$(xcrun simctl list devicetypes -j | python3 -c '
import json, sys
data = json.load(sys.stdin)
phones = [row for row in data["devicetypes"] if row["name"].startswith("iPhone")]
if not phones:
    raise SystemExit("no iPhone device type")
prefer = [row for row in phones if row["name"] in ("iPhone 16", "iPhone 17", "iPhone 15")]
print((prefer or phones)[-1]["identifier"])
')
echo "runtime $RUNTIME"
echo "device $DEVICE"

UDID1=""
UDID2=""
cleanup() {
  if [[ -n "$UDID1" ]]; then
    xcrun simctl delete "$UDID1" || true
  fi
  if [[ -n "$UDID2" ]]; then
    xcrun simctl delete "$UDID2" || true
  fi
}
trap cleanup EXIT

UDID1=$(xcrun simctl create "Last Social 1" "$DEVICE" "$RUNTIME")
UDID2=$(xcrun simctl create "Last Social 2" "$DEVICE" "$RUNTIME")
echo "simulator 1 $UDID1"
echo "simulator 2 $UDID2"

run_one() {
  local label=$1
  local udid=$2
  local log="$BUILD/xcodebuild-$label.log"
  rm -rf "$BUILD/result-$label.xcresult"
  xcodebuild test \
    -project "$ROOT/ios/LastSocial.xcodeproj" \
    -scheme LastSocial \
    -destination "platform=iOS Simulator,id=$udid" \
    -derivedDataPath "$BUILD/DerivedData" \
    -resultBundlePath "$BUILD/result-$label.xcresult" \
    CODE_SIGNING_ALLOWED=NO \
    CODE_SIGNING_REQUIRED=NO \
    -only-testing:LastSocialTests/ProofTests/testFreshPhone \
    2>&1 | tee "$log"
  if grep -q 'recovery phrase (save this' "$log"; then
    echo "the core printed a recovery phrase; that line is not copied"
    exit 1
  fi
  # The simulator is shut down again when xcodebuild returns. The container
  # files are still on disk; simctl will not look them up in that state.
  local root="$HOME/Library/Developer/CoreSimulator/Devices/$udid/data/Containers/Data/Application"
  local file=""
  if [[ -d "$root" ]]; then
    file=$(find "$root" -name proof-result.json -path '*/LastSocial/proof-result.json' -print -quit)
  fi
  if [[ -z "$file" ]]; then
    echo "simulator $label did not write a proof result"
    exit 1
  fi
  cp "$file" "$BUILD/proof-$label.json"
  chmod 600 "$BUILD/proof-$label.json"
}

run_one 1 "$UDID1"
xcrun simctl shutdown "$UDID1" || true
run_one 2 "$UDID2"

python3 - "$BUILD/proof-1.json" "$BUILD/proof-2.json" << 'PY'
import json
import pathlib
import re
import sys

hex64 = re.compile(r"[0-9a-f]{64}\Z")

def require(condition, message):
    if not condition:
        raise SystemExit(message)

rows = []
for path in sys.argv[1:]:
    file = pathlib.Path(path)
    require(file.stat().st_size < 8192, f"{path} is unexpectedly large")
    text = file.read_text(encoding="utf-8")
    require("save this" not in text, f"{path} contains a recovery-phrase banner")
    rows.append(json.loads(text))

for index, row in enumerate(rows, start=1):
    name = f"simulator {index}"
    require(row.get("node_opened") is True, f"{name} did not open a node")
    require(row.get("identity_key_bytes") == 32, f"{name} identity file is not 32 bytes")
    require(row.get("phrase_from_ffi") is False, f"{name} got a phrase from the FFI")
    require(row.get("thumbnail_exif") is False, f"{name} thumbnail has EXIF")
    size = row.get("thumbnail_bytes")
    require(isinstance(size, int) and 0 < size <= 65536, f"{name} thumbnail size")
    require(bool(hex64.fullmatch(row.get("photo_sha256") or "")), f"{name} photo sha256")
    require(row.get("photo_record_omits_gps") is True, f"{name} photo record keeps GPS")
    require(row.get("photo_written") is False, f"{name} wrote a photo without a social schema")
    require(row.get("family_database") is False, f"{name} created Family without an FFI call")
    require(row.get("friends_database") is False, f"{name} created Friends without an FFI call")
    require(row.get("restore_available") is False, f"{name} restored without an FFI call")
    require(row.get("item_roundtrip") is True, f"{name} did not round-trip a record")
    device = row.get("device_id") or ""
    if device:
        require(bool(hex64.fullmatch(device)), f"{name} device id is not 64 hex")
        require(row.get("device_id_excluded_from_backup") is True,
                f"{name} device id is not excluded from backup")
    print(f"{name}: node opened, photo sha256 {row['photo_sha256']}, device id {device or 'not written'}")

left = rows[0].get("device_id") or ""
right = rows[1].get("device_id") or ""
if left and right:
    require(left != right, "the two phones reused one device id")
    print("fresh phones have different device ids")
else:
    print("device id: the core did not write log-sync/device-id on a phone")

print("each phone generated its own photo; matching hashes are the same synthetic picture, not a restore")
print("ffi gaps:")
for gap in rows[0].get("gaps") or []:
    print(f"- {gap}")
print("ios proof: two simulators opened a node; the phrase was not printed; social write and phrase restore are not in the FFI")
PY
