#!/bin/bash
# Create the two proof simulators and start their boot. A new simulator
# takes minutes to boot the first time, so CI runs this first and lets the
# boot overlap the LastDB build. proof.sh waits for each boot with
# `simctl bootstatus`. The UDIDs go to ios/build/simulators, one per line.

set -euo pipefail

ROOT=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
BUILD="$ROOT/ios/build"
mkdir -p "$BUILD"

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

UDID1=$(xcrun simctl create "Last Social 1" "$DEVICE" "$RUNTIME")
UDID2=$(xcrun simctl create "Last Social 2" "$DEVICE" "$RUNTIME")
printf '%s\n%s\n' "$UDID1" "$UDID2" >"$BUILD/simulators"
# `simctl boot` returns once the boot has started. Do not wait here.
xcrun simctl boot "$UDID1"
xcrun simctl boot "$UDID2"
echo "simulator 1 $UDID1"
echo "simulator 2 $UDID2"
