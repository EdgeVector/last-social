#!/bin/bash
# One simulator, three installs of the app. Install 1 creates a node and posts
# a photo. After each run the app is removed and the simulator Keychain is
# reset. Install 2 restores from the recovery phrase. Install 3 pairs by
# scanning the code `lastdb pair qr` shows for install 1's node. Neither the
# phrase nor the pairing code is printed; each on-disk copy is removed as soon
# as it is read. This script uploads nothing: no artifact, no log file, and no
# result bundle.

set -euo pipefail

# Print how long one step took, so a slow step shows in the CI log.
timed() {
  local start=$SECONDS
  "$@"
  echo "took $((SECONDS - start)) s: ${*:2:3}" >&2
}

ROOT=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
BUILD="$ROOT/ios/build"
LIB="$BUILD/liblastdb_ffi-sim.a"
RELAY_BIN="$BUILD/bin/reference_relay"
LASTDB_CLI="$BUILD/bin/lastdb"
SCHEME="$ROOT/ios/LastSocial.xcodeproj/xcshareddata/xcschemes/LastSocial.xcscheme"
if [[ ! -s "$LIB" ]]; then
  echo "build the XCFramework before the proof"
  exit 1
fi
if [[ ! -x "$RELAY_BIN" ]]; then
  echo "build the loopback relay before the proof"
  exit 1
fi
if [[ ! -x "$LASTDB_CLI" ]]; then
  echo "build the lastdb CLI before the proof"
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


UDID1=""
UDID2=""
RELAY_PID=""
PHRASE_PID=""
MAILBOX_PID=""
PAIR_PID=""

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
    shred(build / "pair-qr-handoff")
home = pathlib.Path.home() / "Library/Developer/CoreSimulator/Devices"
for udid in sys.argv[3:]:
    if not udid:
        continue
    root = home / udid / "data/Containers/Data/Application"
    if not root.is_dir():
        continue
    for found in list(root.rglob("*phrase-handoff*")) + list(root.rglob("*pair-qr-handoff*")):
        shred(found)
PY
}

remove_result_bundles() {
  rm -rf "$BUILD/result-1.xcresult" "$BUILD/result-2.xcresult" "$BUILD/result-3.xcresult"
  # The host copy of install 1's node home holds the node identity.
  rm -rf "$BUILD/owner-node"
}

cleanup() {
  local status=$?
  if [[ -n "$RELAY_PID" ]]; then
    kill "$RELAY_PID" >/dev/null 2>&1 || true
  fi
  if [[ -n "$PHRASE_PID" ]]; then
    kill "$PHRASE_PID" >/dev/null 2>&1 || true
  fi
  if [[ -n "$PAIR_PID" ]]; then
    kill "$PAIR_PID" >/dev/null 2>&1 || true
  fi
  if [[ -n "$MAILBOX_PID" ]]; then
    kill "$MAILBOX_PID" >/dev/null 2>&1 || true
  fi
  shred_phrase_files yes "$UDID1" "$UDID2"
  remove_result_bundles
  # A CI runner is thrown away after the job, so only a local run deletes
  # the simulators. The phrase files are already shredded above.
  if [[ -z "${GITHUB_ACTIONS:-}" ]]; then
    for udid in "$UDID1" "$UDID2"; do
      if [[ -n "$udid" ]]; then
        xcrun simctl shutdown "$udid" >/dev/null 2>&1 || true
        xcrun simctl delete "$udid" >/dev/null 2>&1 || true
      fi
    done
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

# A loopback stand-in for the LastDB Cloud mailbox: the presigned-upload
# contract, PUT once, public GET, and DELETE. Only `lastdb pair qr` and the
# paired phone use it.
rm -f "$BUILD/mailbox.addr"
python3 - "$BUILD/mailbox.addr" << 'PY'
import json, os, pathlib, sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

CAP = 64 * 1024

class Mailbox(BaseHTTPRequestHandler):
    def do_POST(self):
        if self.path != "/mailbox/v1/upload":
            return self._send(404, b"")
        body = json.loads(self._read())
        if int(body["size"]) > CAP:
            return self._send(413, b'{"field":"size.max"}')
        key = "m/" + body["address"]
        port = self.server.server_address[1]
        self._send(200, json.dumps({
            "url": f"http://127.0.0.1:{port}/{key}", "expires_in_seconds": 300, "key": key,
        }).encode())

    def do_PUT(self):
        key = self.path.lstrip("/")
        data = self._read()
        if len(data) > CAP or self.headers.get("If-None-Match") != "*":
            return self._send(400, b"")
        if key in self.server.objects:
            return self._send(412, b"")
        self.server.objects[key] = data
        self._send(200, b"")

    def do_GET(self):
        data = self.server.objects.get(self.path.lstrip("/"))
        self._send(404, b"") if data is None else self._send(200, data)

    def do_DELETE(self):
        self.server.objects.pop(self.path.lstrip("/"), None)
        self._send(204, b"")

    def log_message(self, fmt, *args):
        return

    def _read(self):
        return self.rfile.read(int(self.headers.get("Content-Length", "0")))

    def _send(self, status, body):
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if body:
            self.wfile.write(body)

server = ThreadingHTTPServer(("127.0.0.1", 0), Mailbox)
server.objects = {}
child = os.fork()
if child == 0:
    os.setsid()
    server.serve_forever()
    os._exit(0)
pathlib.Path(sys.argv[1]).write_text(f"http://127.0.0.1:{server.server_address[1]}\n{child}\n", encoding="utf-8")
os._exit(0)
PY
MAILBOX_URL=$(head -n 1 "$BUILD/mailbox.addr")
MAILBOX_PID=$(sed -n '2p' "$BUILD/mailbox.addr")
if [[ -z "${MAILBOX_URL:-}" || -z "${MAILBOX_PID:-}" ]]; then
  echo "the loopback mailbox did not bind"
  exit 1
fi
echo "mailbox $MAILBOX_URL"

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
    -destination-timeout 180 \
    -derivedDataPath "$BUILD/DerivedData" \
    -resultBundlePath "$BUILD/result-$label.xcresult" \
    CODE_SIGN_STYLE=Manual \
    CODE_SIGN_IDENTITY=- \
    CODE_SIGNING_ALLOWED=YES \
    CODE_SIGNING_REQUIRED=NO \
    -only-testing:"LastSocialTests/ProofTests/$test" \
    2>&1 | tee "$log"
  local status=${PIPESTATUS[0]}
  set -e
  if grep -q 'recovery phrase (save this' "$log"; then
    echo "the core printed a recovery phrase"
    exit 1
  fi
  local secret
  for secret in "$BUILD/phrase-handoff" "$BUILD/pair-qr-secret"; do
  if [[ -f "$secret" ]]; then
    if ! python3 - "$secret" "$log" "$BUILD/result-$label.xcresult" << 'PY'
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
      echo "a recovery phrase or pairing secret was written to a log or a result bundle"
      exit 1
    fi
  fi
  done
  if [[ "$status" -ne 0 ]]; then
    echo "xcodebuild test failed"
    exit "$status"
  fi
}

# CI boots the simulators in an earlier step. Locally, boot them now.
if [[ ! -s "$BUILD/simulators" ]]; then
  "$ROOT/ios/scripts/boot-simulators.sh"
fi
UDID1=$(sed -n '1p' "$BUILD/simulators")
# Install 2 runs on the same simulator. The names stay apart so each step
# says which install it reads.
UDID2="$UDID1"
rm -f "$BUILD/simulators"
echo "simulator $UDID1"
timed xcrun simctl bootstatus "$UDID1" -b >/dev/null

set_scheme "$RELAY_URL" "" ""
run_test 1 "$UDID1" testSetupPhone
copy_tree_file "$UDID1" proof-result.json "$BUILD/proof-1.json"
copy_tree_file "$UDID1" phrase-handoff "$BUILD/phrase-handoff"
# The runner copy is the one the second phone will read. Drop install 1's file now.
shred_phrase_files no "$UDID1"
DATABASE_IDS=$(python3 - "$BUILD/proof-1.json" << 'PY'
import json, pathlib, sys
row = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
family = row.get("family_id") or ""
friends = row.get("friends_id") or ""
if not family or not friends:
    raise SystemExit("install 1 did not record database ids")
print(f"{family},{friends}")
PY
)
echo "databases recorded"

# The owner's node shows the pairing code. Install 1's node home is copied to
# the host before the app is removed, and the host's `lastdb` CLI serves it as
# the owner's computer would. The CLI waits in the background until the phone
# takes the code. The copy holds the node identity, so it is deleted at the end.
SIM1_DATA=$(xcrun simctl get_app_container "$UDID1" com.edgevector.lastsocial data)
if [[ ! -s "$SIM1_DATA/Library/Application Support/LastSocial/node/identity.key" ]]; then
  echo "install 1 has no node home to pair from"
  exit 1
fi
echo "at $SECONDS s: terminate"
xcrun simctl terminate "$UDID1" com.edgevector.lastsocial >/dev/null 2>&1 || true
echo "at $SECONDS s: terminated"
rm -rf "$BUILD/owner-node"
cp -R "$SIM1_DATA/Library/Application Support/LastSocial/node" "$BUILD/owner-node"
chmod -R go-rwx "$BUILD/owner-node"
SIM1_HOME="$BUILD/owner-node"
rm -f "$BUILD/pair-qr-handoff" "$BUILD/pair-qr-secret" "$BUILD/pair-qr.json" "$BUILD/pair-done.json"
mkfifo "$BUILD/pair-qr.fifo"
python3 - "$LASTDB_CLI" "$SIM1_HOME" "$MAILBOX_URL" "$BUILD" << 'PY' &
import json, os, pathlib, subprocess, sys
cli, home, mailbox, build = sys.argv[1:]
build = pathlib.Path(build)
env = {k: v for k, v in os.environ.items() if k != "LASTDB_PAIRING"}
env.update(LASTDB_HOME=home, LASTDB_DEV_LOCAL_MAILBOX=mailbox)
proc = subprocess.Popen([cli, "--data-dir", home, "pair", "qr", "--for", "2h", "--json"],
                        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env)
first = proc.stdout.readline()
signal = open(build / "pair-qr.fifo", "w")
if not first:
    signal.write("fail\n")
    signal.close()
    print("lastdb pair qr printed no code: " + proc.stderr.read().strip()[-400:], file=sys.stderr)
    raise SystemExit(1)
shown = json.loads(first)
code = json.loads(shown["qr"])
for name, text in (("pair-qr-handoff", shown["qr"]), ("pair-qr-secret", code["s"])):
    path = build / name
    path.write_text(text, encoding="utf-8")
    path.chmod(0o600)
public = {k: v for k, v in shown.items() if k != "qr"}
(build / "pair-qr.json").write_text(json.dumps(public), encoding="utf-8")
signal.write("ok\n")
signal.close()
done = proc.stdout.readline()
status = proc.wait(timeout=60)
(build / "pair-done.json").write_text(done or "null", encoding="utf-8")
raise SystemExit(status)
PY
PAIR_PID=$!
read -r PAIR_READY < "$BUILD/pair-qr.fifo"
rm -f "$BUILD/pair-qr.fifo"
if [[ "$PAIR_READY" != "ok" ]]; then
  echo "lastdb pair qr did not show a code"
  exit 1
fi
echo "pairing code shown"
echo "at $SECONDS s: code shown"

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

# A fresh install: the app container, and with it the node home and the
# device id, goes away with the app. The Keychain is reset as well.
echo "at $SECONDS s: terminate"
xcrun simctl terminate "$UDID2" com.edgevector.lastsocial >/dev/null 2>&1 || true
echo "at $SECONDS s: terminated"
timed xcrun simctl uninstall "$UDID2" com.edgevector.lastsocial
timed xcrun simctl keychain "$UDID2" reset
set_scheme "$RELAY_URL" "$PHRASE_PORT" "$DATABASE_IDS"
find "$BUILD/DerivedData" -name '*.xctestrun' -delete
APP=$(find "$BUILD/DerivedData/Build/Products" -path '*Debug-iphonesimulator/LastSocial.app' -type d -print -quit)
if [[ -z "$APP" ]]; then
  echo "the simulator app was not built"
  exit 1
fi
timed xcrun simctl install "$UDID2" "$APP"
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
timed xcrun simctl spawn "$UDID2" launchctl setenv LAST_SOCIAL_RELAY_URL "$RELAY_URL" || true
xcrun simctl spawn "$UDID2" launchctl setenv LAST_SOCIAL_PHRASE_PORT "$PHRASE_PORT" || true
xcrun simctl spawn "$UDID2" launchctl setenv LAST_SOCIAL_DATABASE_IDS "$DATABASE_IDS" || true
run_test 2 "$UDID2" testRestoredPhone
if [[ -n "$PHRASE_PID" ]]; then
  kill "$PHRASE_PID" >/dev/null 2>&1 || true
  PHRASE_PID=""
fi
copy_tree_file "$UDID2" proof-result.json "$BUILD/proof-2.json"

# Install 3, a fresh install with an empty Keychain, pairs by scanning the code.
xcrun simctl terminate "$UDID2" com.edgevector.lastsocial >/dev/null 2>&1 || true
xcrun simctl uninstall "$UDID2" com.edgevector.lastsocial
xcrun simctl keychain "$UDID2" reset
xcrun simctl install "$UDID2" "$APP"
DATA=$(xcrun simctl get_app_container "$UDID2" com.edgevector.lastsocial data)
mkdir -p "$DATA/Library/Application Support/LastSocial"
cp "$BUILD/pair-qr-handoff" "$DATA/Library/Application Support/LastSocial/pair-qr-handoff"
chmod 600 "$DATA/Library/Application Support/LastSocial/pair-qr-handoff"
printf '%s' "$RELAY_URL" >"$DATA/Library/Application Support/LastSocial/relay-url"
printf '%s' "$MAILBOX_URL" >"$DATA/Library/Application Support/LastSocial/mailbox-url"
run_test 3 "$UDID2" testPairedPhone
set +e
wait "$PAIR_PID"
PAIR_STATUS=$?
set -e
PAIR_PID=""
if [[ "$PAIR_STATUS" -ne 0 ]]; then
  echo "lastdb pair qr did not finish: exit $PAIR_STATUS"
  exit 1
fi
copy_tree_file "$UDID2" proof-result.json "$BUILD/proof-3.json"
copy_tree_file "$UDID2" pair-ended.json "$BUILD/pair-ended.json"
copy_tree_file "$UDID2" feed-proof.json "$BUILD/feed-proof.json"
copy_tree_file "$UDID2" sharing-proof.json "$BUILD/sharing-proof.json"
python3 - "$BUILD" "$MAILBOX_URL" << 'PY'
import json, pathlib, sys, urllib.error, urllib.request
build, mailbox = pathlib.Path(sys.argv[1]), sys.argv[2]
shown = json.loads((build / "pair-qr.json").read_text())
done = json.loads((build / "pair-done.json").read_text())
if done != {"paired": True}:
    raise SystemExit(f"lastdb pair qr did not see the phone take the code: {done!r}")
try:
    urllib.request.urlopen(f"{mailbox}/m/{shown['address']}", timeout=10)
    raise SystemExit("the pairing object is still in the mailbox")
except urllib.error.HTTPError as error:
    if error.code != 404:
        raise SystemExit(f"mailbox read after pairing: HTTP {error.code}")
feed = json.loads((build / "feed-proof.json").read_text())
print(f"feed diagnostics: after_comment_turns={feed.pop('after_comment_turns', None)}")
want = {
    "first_changed_family": True,
    "quiet_turn_skipped_all": True,
    "changed_after_comment": True,
    "comment_read": True,
    "reaction_read": True,
    "comment_deleted": True,
    "second_delete_found": False,
}
if feed != want:
    raise SystemExit(f"the feed proof failed: {feed!r}")
shared = json.loads((build / "sharing-proof.json").read_text())
print(f"sharing diagnostics: turns={shared.pop('turns', None)}")
days = shared.pop("grant_days", 0)
want = {
    "slots_posted": 3,
    "invites_received": 1,
    "joined": True,
    "post_read": True,
    "role": "submit",
    "comment_was_proposal": True,
    "comment_accepted": True,
    "owner_delete_reached": True,
}
if shared != want or abs(days - 7) > 0.01:
    raise SystemExit(f"the sharing proof failed: {shared!r}, grant {days} days")
ended = json.loads((build / "pair-ended.json").read_text())
if ended != {"paired_home_deleted": True, "paired_seed_deleted": True}:
    raise SystemExit(f"the ended pairing was not wiped: {ended!r}")
PY

python3 - "$BUILD/proof-1.json" "$BUILD/proof-3.json" "$BUILD/pair-qr-secret" "$BUILD/pair-qr-handoff" "$BUILD/pair-qr.json" "$BUILD/xcodebuild-1.log" "$BUILD/xcodebuild-2.log" "$BUILD/xcodebuild-3.log" "$BUILD/result-3.xcresult" "$HOME/Library/Developer/CoreSimulator/Devices/$UDID2/data/Containers/Data/Application" << 'PY'
import json, pathlib, sys
proof_1, proof_3, secret_path, handoff_path, shown_path, *scanned = sys.argv[1:]
logs, device_2 = scanned[:-1], scanned[-1]

def shred(path):
    file = pathlib.Path(path)
    if file.is_file():
        file.write_bytes(b"\0" * file.stat().st_size)
        file.unlink()

secret = pathlib.Path(secret_path).read_bytes().strip()
shred(secret_path)
shred(handoff_path)
for found in pathlib.Path(device_2).rglob("pair-qr-handoff") if pathlib.Path(device_2).is_dir() else []:
    shred(found)
if len(secret) != 64:
    raise SystemExit("the pairing secret was not 32 bytes of hex")

def leaked(path):
    file = pathlib.Path(path)
    if not file.exists():
        return False
    files = [file] if file.is_file() else [child for child in file.rglob("*") if child.is_file()]
    return any(secret in child.read_bytes() for child in files)

for path in [proof_1, proof_3, shown_path, *logs]:
    if leaked(path):
        raise SystemExit("the pairing secret was written to a log, a result bundle, or a proof file")

left = json.loads(pathlib.Path(proof_1).read_text())
paired = json.loads(pathlib.Path(proof_3).read_text())
shown = json.loads(pathlib.Path(shown_path).read_text())
checks = [
    (paired.get("role") == "paired", "install 3 did not pair"),
    (paired.get("family_id") == left.get("family_id"), "the paired phone has another Family"),
    (paired.get("friends_id") == left.get("friends_id"), "the paired phone has another Friends"),
    (paired.get("feed") == left.get("feed"), "the paired feed is not equal"),
    (paired.get("original_sha256") == left.get("photo_sha256"), "the paired original is not the Photo key"),
    (paired.get("device_id") != left.get("device_id"), "the paired phone reused the node's device id"),
    (paired.get("identity_key_bytes") == 0, "the paired phone wrote identity.key"),
    (paired.get("pairing_expires_ms") == shown.get("device_expires_ms"), "the pairing end time changed"),
]
for ok, message in checks:
    if not ok:
        raise SystemExit(message)
lifetime = shown["device_expires_ms"] - (shown["exp_ms"] - 5 * 60 * 1000)
if abs(lifetime - 2 * 3600 * 1000) > 5000:
    raise SystemExit(f"the pairing lifetime is {lifetime} ms, not 2 hours")
print(f"(d) install 3 paired by scanning `lastdb pair qr` for node {shown['fingerprint']}: same Family, Friends, and feed, device {paired['device_id']}")
print("(e) at the pairing end the core deleted the paired home and the app deleted the Keychain seed")
print("(f) feed: the relay reported Family changed, then a quiet turn skipped every database; a comment and a reaction read back, and the owner deleted the comment")
print("(g) sharing: a contact-first mailbox invite to Friends (re-posted twice, read once), a 7-day submit grant, the friend joined and read the post, its comment was a proposal this node accepted, and the owner's delete reached the friend")
print("ios proof: the pairing code opened once and its secret was not printed")
PY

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

require(left.get("role") == "setup", "install 1 did not set up a phone")
require(right.get("role") == "restore", "install 2 did not restore a phone")
for name, row in (("install 1", left), ("install 2", right)):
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

require(left.get("phrase_confirmed") is True, "install 1 did not confirm the phrase")
require(left.get("phrase_word_count") == 24, "install 1 did not count 24 words")
require(right.get("phrase_word_count") == 0, "install 2 stored a phrase count")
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
print(f"(a) install 1 set up a node, confirmed the phrase, created Family and Friends, posted photo {photo}, device {left['device_id']}")
print(f"(b) install 2, after uninstall and a Keychain reset, restored Family and Friends, the feed is equal, and the original sha256 equals the Photo key {photo}")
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
# The script writes the phrase only at the top of the build folder, so the
# check reads that level and skips the large cargo and DerivedData trees.
if root.is_dir():
    leftovers.extend(path for path in root.glob("*phrase-handoff*") if path.is_file())
    leftovers.extend(path for path in root.glob("pair-qr-*") if path.is_file())
    if (root / "owner-node").exists():
        leftovers.append(root / "owner-node")
for device in (device_1, device_2):
    directory = pathlib.Path(device) / "data/Containers/Data/Application"
    if directory.is_dir():
        leftovers.extend(path for path in directory.rglob("*phrase-handoff*") if path.is_file())
        leftovers.extend(path for path in directory.rglob("pair-qr-*") if path.is_file())
for bundle in (root / "result-1.xcresult", root / "result-2.xcresult", root / "result-3.xcresult"):
    if bundle.exists():
        raise SystemExit("a result bundle was still on disk")
if leftovers:
    raise SystemExit("a phrase file was still on disk")
PY
