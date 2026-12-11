#!/bin/bash
# Create the proof simulator and start its boot. A new simulator takes
# minutes to boot and to launch its first app, so CI runs this first and lets
# that overlap the cache restore. proof.sh waits with `simctl bootstatus`.
# The UDID goes to ios/build/simulators.
#
# One simulator, not two: two iOS simulators booting at once stall the
# 3-core, 7 GB GitHub macOS runner. The restore runs on a fresh install of
# the app on the same simulator (uninstall, Keychain reset, install).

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

# `boot-simulators.sh create` only creates the simulator, so the app can build
# for it before the boot loads the runner. A later call boots that one.
UDID=$(head -n 1 "$BUILD/simulators" 2>/dev/null || true)
if [[ -z "$UDID" ]]; then
  UDID=$(xcrun simctl create "Last Social" "$DEVICE" "$RUNTIME")
  printf '%s\n' "$UDID" >"$BUILD/simulators"
fi
if [[ "${1:-}" == "create" ]]; then
  echo "simulator $UDID (not booted)"
  exit 0
fi
xcrun simctl boot "$UDID"
# The first app launch on a new simulator is slow. Launch Settings now, in
# the background, so the proof's first test does not pay for it.
nohup xcrun simctl launch "$UDID" com.apple.Preferences >/dev/null 2>&1 &
# The first xcodebuild on a runner spends a minute or more on first-launch
# work. Start it now so it overlaps the cargo build.
nohup xcodebuild -version >/dev/null 2>&1 &
echo "simulator $UDID"
