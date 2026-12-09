#!/bin/bash
# Two simulators. Simulator 1 creates a node and posts a photo. Simulator 2
# restores from the recovery phrase. The phrase is never printed. The only
# copy on disk is removed as soon as the restore has read it. This script
# uploads nothing: no artifact, no log file, and no result bundle.

set -euo pipefail

ROOT=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
BUILD="$ROOT/ios/build"
LIB="$BUILD/liblastdb_ffi-sim.a"
RELAY_BIN="$BUILD/lastdb/target/debug/reference_relay"
SCHEME="$ROOT/ios/LastSocial.xcodeproj/xcshareddata/xcschemes/LastSocial.xcscheme"
if [[ ! -s "$LIB" ]]; then
  echo "build the XCFramework before the proof"
  exit 1
fi
if [[ ! -x "$RELAY_BIN" ]]; then
  echo "build the loopback relay before the proof"
  exit 1
fi

if grep -nE 'pairingImport\(' "$ROOT/ios/LastSocial/"*.swift; then
  echo "the app calls pairing import"
  exit 1
fi
if grep -n 'identity.key' "$ROOT/ios/LastSocial/"*.swift | grep -q 'contentsOf'; then
  echo "the app reads the identity file"
  exit 1
fi
if grep -nE 'actions/upload-artifact|uses:.*upload-artifact' "$ROOT/.github/workflows/"*.yml; then
  echo "the workflow uploads an artifact"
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
RELAY_PID=""
PHRASE_PID=""

# Overwrite and unlink every recovery-phrase file. include_build is "yes"
# or "no". Remaining arguments are simulator UDIDs.
shred_phrase_files() {
  python3 - "$1" "$BUILD" "${@:2}" << 'PY' || true
import pathlib, sys

def shred(path):
    if not path.is_file():
        return
    size = path.stat().st_size
    path.write_bytes(b"\0" * size)
    path.unlink()

include_build = sys.argv[1] == "yes"
build = pathlib.Path(sys.argv[2])
if include_build:
    shred(build / "phrase-handoff")
home = pathlib.Path.home() / "Library/Developer/CoreSimulator/Devices"
for udid in sys.argv[3:]:
    if not udid:
        continue
    root = home / udid / "data/Containers/Data/Application"
    if not root.is_dir():
        continue
    for found in list(root.rglob("*phrase-handoff*")):
        shred(found)
PY
}

remove_result_bundles() {
  rm -rf "$BUILD/result-1.xcresult" "$BUILD/result-2.xcresult"
}

cleanup() {
  local status=$?
  if [[ -n "$RELAY_PID" ]]; then
    kill "$RELAY_PID" >/dev/null 2>&1 || true
  fi
  if [[ -n "$PHRASE_PID" ]]; then
    kill "$PHRASE_PID" >/dev/null 2>&1 || true
  fi
  shred_phrase_files yes "$UDID1" "$UDID2"
  remove_result_bundles
  if [[ -n "$UDID1" ]]; then
    xcrun simctl delete "$UDID1" >/dev/null 2>&1 || true
  fi
  if [[ -n "$UDID2" ]]; then
    xcrun simctl delete "$UDID2" >/dev/null 2>&1 || true
  fi
  python3 - "$SCHEME" "" "" "" << 'PY' || true
import pathlib, re, sys
path, relay, port, ids = sys.argv[1:]
file = pathlib.Path(path)
text = file.read_text(encoding="utf-8")
for key, value in (
    ("LAST_SOCIAL_RELAY_URL", relay),
    ("LAST_SOCIAL_PHRASE_PORT", port),
    ("LAST_SOCIAL_DATABASE_IDS", ids),
):
    def place(match, literal=value):
        return match.group(1) + literal + match.group(2)
    text, count = re.subn(
        rf'(key = "{key}"\s+value = ")[^"]*(")',
        place,
        text,
    )
    if count < 1:
        raise SystemExit(0)
file.write_text(text, encoding="utf-8")
PY
  exit "$status"
}
trap cleanup EXIT

mkdir -p "$BUILD/relay-data"
rm -f "$BUILD/relay.addr" "$BUILD/relay.err"
python3 - "$RELAY_BIN" "$BUILD/relay-data" "$BUILD/relay.err" "$BUILD/relay.addr" << 'PY'
import os
import subprocess
import pathlib
import sys

binary, data, err, addr_path = sys.argv[1:]
relay = subprocess.Popen(
    [binary, "--listen", "127.0.0.1:0", "--data-dir", data],
    stdout=subprocess.PIPE,
    stderr=open(err, "w"),
)
line = relay.stdout.readline() if relay.stdout is not None else b""
if not line:
    raise SystemExit("the relay did not bind")
pathlib.Path(addr_path).write_text(line.decode() + f"{relay.pid}\n", encoding="utf-8")
if os.fork() == 0:
    os.setsid()
    relay.wait()
    os._exit(0)
os._exit(0)
PY
RELAY_ADDR=$(head -n 1 "$BUILD/relay.addr")
RELAY_PID=$(sed -n '2p' "$BUILD/relay.addr")
if [[ -z "${RELAY_ADDR:-}" || -z "${RELAY_PID:-}" ]]; then
  echo "the relay did not bind"
  exit 1
fi
RELAY_URL="http://${RELAY_ADDR}"
echo "relay $RELAY_URL"

set_scheme() {
  python3 - "$SCHEME" "$1" "$2" "$3" << 'PY'
import pathlib, re, sys
path, relay, port, ids = sys.argv[1:]
for value in (relay, port, ids):
    if any(ch in value for ch in '"<&'):
        raise SystemExit("a scheme value has a character the scheme cannot store")
file = pathlib.Path(path)
text = file.read_text(encoding="utf-8")
for key, value in (
    ("LAST_SOCIAL_RELAY_URL", relay),
    ("LAST_SOCIAL_PHRASE_PORT", port),
    ("LAST_SOCIAL_DATABASE_IDS", ids),
):
    def place(match, literal=value):
        return match.group(1) + literal + match.group(2)
    text, count = re.subn(
        rf'(key = "{key}"\s+value = ")[^"]*(")',
        place,
        text,
    )
    if count < 1:
        raise SystemExit(f"the scheme is missing {key}")
file.write_text(text, encoding="utf-8")
PY
}

copy_tree_file() {
  local udid=$1
  local name=$2
  local dest=$3
  local root="$HOME/Library/Developer/CoreSimulator/Devices/$udid/data/Containers/Data/Application"
  local file=""
  if [[ -d "$root" ]]; then
    file=$(find "$root" -name "$name" -path "*/LastSocial/$name" -print -quit)
  fi
  if [[ -z "$file" ]]; then
    echo "simulator did not write $name"
    exit 1
  fi
  cp "$file" "$dest"
  chmod 600 "$dest"
}

run_test() {
  local label=$1
  local udid=$2
  local test=$3
  local log="$BUILD/xcodebuild-$label.log"
  rm -rf "$BUILD/result-$label.xcresult"
  set +e
  xcodebuild test \
    -project "$ROOT/ios/LastSocial.xcodeproj" \
    -scheme LastSocial \
    -destination "platform=iOS Simulator,id=$udid" \
    -derivedDataPath "$BUILD/DerivedData" \
    -resultBundlePath "$BUILD/result-$label.xcresult" \
    CODE_SIGNING_ALLOWED=NO \
    CODE_SIGNING_REQUIRED=NO \
    -only-testing:"LastSocialTests/ProofTests/$test" \
    2>&1 | tee "$log"
  local status=${PIPESTATUS[0]}
  set -e
  if grep -q 'recovery phrase (save this' "$log"; then
    echo "the core printed a recovery phrase"
    exit 1
  fi
  if [[ -f "$BUILD/phrase-handoff" ]]; then
    if ! python3 - "$BUILD/phrase-handoff" "$log" "$BUILD/result-$label.xcresult" << 'PY'
import pathlib, sys
needle = pathlib.Path(sys.argv[1]).read_bytes().strip()

def leaked(path):
    file = pathlib.Path(path)
    if not file.exists():
        return False
    if file.is_file():
        return needle in file.read_bytes()
    for child in file.rglob("*"):
        if child.is_file() and needle in child.read_bytes():
            return True
    return False

for path in sys.argv[2:]:
    if leaked(path):
        raise SystemExit(1)
PY
    then
      echo "the recovery phrase was written to a log or a result bundle"
      exit 1
    fi
  fi
  if [[ "$status" -ne 0 ]]; then
    echo "xcodebuild test failed"
    exit "$status"
  fi
}

UDID1=$(xcrun simctl create "Last Social 1" "$DEVICE" "$RUNTIME")
UDID2=$(xcrun simctl create "Last Social 2" "$DEVICE" "$RUNTIME")
echo "simulator 1 $UDID1"
echo "simulator 2 $UDID2"

set_scheme "$RELAY_URL" "" ""
run_test 1 "$UDID1" testSetupPhone
copy_tree_file "$UDID1" proof-result.json "$BUILD/proof-1.json"
copy_tree_file "$UDID1" phrase-handoff "$BUILD/phrase-handoff"
# The runner copy is the one the second phone will read. Drop simulator 1's file now.
shred_phrase_files no "$UDID1"
DATABASE_IDS=$(python3 - "$BUILD/proof-1.json" << 'PY'
import json, pathlib, sys
row = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
family = row.get("family_id") or ""
friends = row.get("friends_id") or ""
if not family or not friends:
    raise SystemExit("simulator 1 did not record database ids")
print(f"{family},{friends}")
PY
)
echo "databases recorded"

rm -f "$BUILD/phrase.port"
python3 - "$BUILD/phrase-handoff" "$BUILD/phrase.port" << 'PY'
import os
import pathlib
import socket
import sys

phrase = pathlib.Path(sys.argv[1]).read_bytes()
server = socket.socket()
server.bind(("127.0.0.1", 0))
server.listen(1)
port = server.getsockname()[1]
child = os.fork()
if child == 0:
    os.setsid()
    conn, _ = server.accept()
    conn.recv(4096)
    head = f"HTTP/1.1 200 OK\r\nContent-Length: {len(phrase)}\r\nConnection: close\r\n\r\n".encode()
    conn.sendall(head + phrase)
    phrase = b"\0" * len(phrase)
    conn.close()
    os._exit(0)
pathlib.Path(sys.argv[2]).write_text(f"{port}\n{child}\n", encoding="utf-8")
os._exit(0)
PY
PHRASE_PORT=$(head -n 1 "$BUILD/phrase.port")
PHRASE_PID=$(sed -n '2p' "$BUILD/phrase.port")
if [[ -z "${PHRASE_PORT:-}" || -z "${PHRASE_PID:-}" ]]; then
  echo "the phrase handoff did not bind"
  exit 1
fi

xcrun simctl shutdown "$UDID1" >/dev/null 2>&1 || true
set_scheme "$RELAY_URL" "$PHRASE_PORT" "$DATABASE_IDS"
find "$BUILD/DerivedData" -name '*.xctestrun' -delete
xcrun simctl boot "$UDID2" >/dev/null 2>&1 || true
xcrun simctl bootstatus "$UDID2" -b >/dev/null
APP=$(find "$BUILD/DerivedData/Build/Products" -path '*Debug-iphonesimulator/LastSocial.app' -type d -print -quit)
if [[ -z "$APP" ]]; then
  echo "the simulator app was not built"
  exit 1
fi
xcrun simctl install "$UDID2" "$APP"
DATA=$(xcrun simctl get_app_container "$UDID2" com.edgevector.lastsocial data)
mkdir -p "$DATA/Library/Application Support/LastSocial"
cp "$BUILD/phrase-handoff" "$DATA/Library/Application Support/LastSocial/phrase-handoff"
chmod 600 "$DATA/Library/Application Support/LastSocial/phrase-handoff"
printf '%s' "$RELAY_URL" >"$DATA/Library/Application Support/LastSocial/relay-url"
chmod 600 "$DATA/Library/Application Support/LastSocial/relay-url"
python3 - "$BUILD/proof-1.json" "$DATA/Library/Application Support/LastSocial/database-ids.json" << 'PY'
import json, pathlib, sys
row = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
path = pathlib.Path(sys.argv[2])
path.write_text(json.dumps({"family": row["family_id"], "friends": row["friends_id"]}), encoding="utf-8")
path.chmod(0o600)
PY
xcrun simctl spawn "$UDID2" launchctl setenv LAST_SOCIAL_RELAY_URL "$RELAY_URL" || true
xcrun simctl spawn "$UDID2" launchctl setenv LAST_SOCIAL_PHRASE_PORT "$PHRASE_PORT" || true
xcrun simctl spawn "$UDID2" launchctl setenv LAST_SOCIAL_DATABASE_IDS "$DATABASE_IDS" || true
run_test 2 "$UDID2" testRestoredPhone
if [[ -n "$PHRASE_PID" ]]; then
  kill "$PHRASE_PID" >/dev/null 2>&1 || true
  PHRASE_PID=""
fi
copy_tree_file "$UDID2" proof-result.json "$BUILD/proof-2.json"

python3 - "$BUILD/proof-1.json" "$BUILD/proof-2.json" "$BUILD/phrase-handoff" "$BUILD/xcodebuild-1.log" "$BUILD/xcodebuild-2.log" "$BUILD/relay.err" "$SCHEME" "$BUILD/result-1.xcresult" "$BUILD/result-2.xcresult" "$HOME/Library/Developer/CoreSimulator/Devices/$UDID1/data/Containers/Data/Application" "$HOME/Library/Developer/CoreSimulator/Devices/$UDID2/data/Containers/Data/Application" << 'PY'
import json
import pathlib
import re
import sys

(
    proof_1, proof_2, phrase_path, log_1, log_2, relay_err, scheme,
    bundle_1, bundle_2, device_1, device_2,
) = sys.argv[1:]

def shred(path):
    file = pathlib.Path(path)
    if not file.is_file():
        return
    size = file.stat().st_size
    file.write_bytes(b"\0" * size)
    file.unlink()

phrase_file = pathlib.Path(phrase_path)
phrase = phrase_file.read_text(encoding="utf-8").strip()
# The restore has read the phrase. Remove every on-disk copy before any
# log or result bundle is inspected, so a later failure cannot upload it.
shred(phrase_file)
for root in (device_1, device_2):
    directory = pathlib.Path(root)
    if not directory.is_dir():
        continue
    for found in list(directory.rglob("*phrase-handoff*")):
        shred(found)
if phrase_file.exists():
    raise SystemExit("the phrase file was still on disk after the restore")

words = phrase.split()
if not (len(words) == 24 and all(word.isascii() and word.isalpha() for word in words)):
    raise SystemExit("the handoff was not a 24-word phrase")
needle = phrase.encode()

def leaked(path):
    file = pathlib.Path(path)
    if not file.exists():
        return False
    if file.is_file():
        return needle in file.read_bytes()
    for child in file.rglob("*"):
        if child.is_file() and needle in child.read_bytes():
            return True
    return False

for path in (proof_1, proof_2, log_1, log_2, relay_err, scheme, bundle_1, bundle_2):
    if leaked(path):
        raise SystemExit("the recovery phrase was written to a log or a result bundle")

hex64 = re.compile(r"[0-9a-f]{64}\Z")

def load(path):
    file = pathlib.Path(path)
    if file.stat().st_size > 65536:
        raise SystemExit(f"{path} is unexpectedly large")
    text = file.read_text(encoding="utf-8")
    if "save this" in text:
        raise SystemExit(f"{path} contains a recovery-phrase banner")
    return json.loads(text)

def record(text, label):
    try:
        value = json.loads(text)
    except ValueError as error:
        raise SystemExit(f"{label} is not JSON") from error
    if not isinstance(value, dict):
        raise SystemExit(f"{label} is not a record")
    return value

left = load(proof_1)
right = load(proof_2)

def require(condition, message):
    if not condition:
        raise SystemExit(message)

require(left.get("role") == "setup", "simulator 1 did not set up a phone")
require(right.get("role") == "restore", "simulator 2 did not restore a phone")
for name, row in (("simulator 1", left), ("simulator 2", right)):
    require(row.get("node_opened") is True, f"{name} did not open a node")
    require(row.get("family_database") is True, f"{name} is missing Family")
    require(row.get("friends_database") is True, f"{name} is missing Friends")
    require(row.get("photo_written") is True, f"{name} did not write the photo")
    require(row.get("thumbnail_exif") is False, f"{name} thumbnail has EXIF")
    require(row.get("photo_record_omits_gps") is True, f"{name} photo record keeps GPS")
    require(row.get("identity_key_bytes") == 32, f"{name} identity file is not 32 bytes")
    require(row.get("device_id_excluded_from_backup") is True, f"{name} device id is not excluded from backup")
    device = row.get("device_id") or ""
    require(bool(hex64.fullmatch(device)), f"{name} device id is not 64 lowercase hex")
    photo = row.get("photo_sha256") or ""
    require(bool(hex64.fullmatch(photo)), f"{name} photo sha256")
    require(row.get("photo_key") == photo, f"{name} photo key is not the sha256")
    require(row.get("original_sha256") == photo, f"{name} original sha256 is not the Photo key")
    size = row.get("thumbnail_bytes")
    require(isinstance(size, int) and 0 < size <= 65536, f"{name} thumbnail size")
    feed = row.get("feed")
    require(isinstance(feed, list) and len(feed) == 1, f"{name} feed is not one post")
    require(feed[0].get("post_id") == row.get("post_id"), f"{name} feed post does not match")

require(left.get("phrase_confirmed") is True, "simulator 1 did not confirm the phrase")
require(left.get("phrase_word_count") == 24, "simulator 1 did not count 24 words")
require(right.get("phrase_word_count") == 0, "simulator 2 stored a phrase count")
require(left.get("family_id") == right.get("family_id"), "Family did not restore")
require(left.get("friends_id") == right.get("friends_id"), "Friends did not restore")
require(left.get("photo_sha256") == right.get("photo_sha256"), "the photo sha256 changed")
require(left.get("post_id") == right.get("post_id"), "the post id changed")
require(record(left["photo_record_json"], "photo") == record(right["photo_record_json"], "restored photo"),
        "the photo record changed")
require(record(left["post_record_json"], "post") == record(right["post_record_json"], "restored post"),
        "the post record changed")
require(left["feed"] == right["feed"], "the feed is not equal")
require(left["device_id"] != right["device_id"], "the restored phone reused the device id")

photo = left["photo_sha256"]
print(f"(a) simulator 1 set up a node, confirmed the phrase, created Family and Friends, posted photo {photo}, device {left['device_id']}")
print(f"(b) simulator 2 restored Family and Friends, the feed is equal, and the original sha256 equals the Photo key {photo}")
print(f"(c) device ids differ: {left['device_id']} and {right['device_id']}")
print("ios proof: the phrase file was deleted when the restore read it, and it was not printed")
phrase = ""
PY
remove_result_bundles
shred_phrase_files yes "$UDID1" "$UDID2"
python3 - "$BUILD" "$HOME/Library/Developer/CoreSimulator/Devices/$UDID1" "$HOME/Library/Developer/CoreSimulator/Devices/$UDID2" << 'PY'
import pathlib, sys
build, device_1, device_2 = sys.argv[1:]
leftovers = []
root = pathlib.Path(build)
if root.is_dir():
    leftovers.extend(path for path in root.rglob("*phrase-handoff*") if path.is_file())
for device in (device_1, device_2):
    directory = pathlib.Path(device)
    if directory.is_dir():
        leftovers.extend(path for path in directory.rglob("*phrase-handoff*") if path.is_file())
for bundle in (root / "result-1.xcresult", root / "result-2.xcresult"):
    if bundle.exists():
        raise SystemExit("a result bundle was still on disk")
if leftovers:
    raise SystemExit("a phrase file was still on disk")
PY
