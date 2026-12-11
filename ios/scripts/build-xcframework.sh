#!/bin/bash
# Build lastdb_ffi as an XCFramework from the pinned LastDB commit.
# The simulator slice is what the app links. The device slice is unsigned and optional.
#
# LAST_SOCIAL_TARGET=device-release builds only the release library for
# aarch64-apple-ios, as ios/build/liblastdb_ffi-device.a, with the Swift
# bindings. The TestFlight archive links it. It skips the simulator slice,
# the relay and the CLI.

set -euo pipefail

ROOT=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
PIN=$(tr -d '[:space:]' < "$ROOT/ios/LASTDB_SHA")
if [[ ! "$PIN" =~ ^[0-9a-f]{40}$ ]]; then
  echo "LASTDB_SHA is not 40 hex characters"
  exit 1
fi

if [[ -f "$HOME/.cargo/env" ]]; then
  # shellcheck disable=SC1090
  . "$HOME/.cargo/env"
fi

unset GH_TOKEN GITHUB_TOKEN GIT_ASKPASS || true
export GIT_TERMINAL_PROMPT=0
export IPHONEOS_DEPLOYMENT_TARGET=17.0

BUILD="$ROOT/ios/build"
SRC="$BUILD/lastdb"
# Cargo output lives outside the source checkout so CI can cache it by pin.
export CARGO_TARGET_DIR="$BUILD/target"
mkdir -p "$BUILD"
if [[ "$(git -C "$SRC" rev-parse HEAD 2>/dev/null || true)" != "$PIN" ]]; then
  rm -rf "$SRC"
  git init -q "$SRC"
  git -C "$SRC" remote add origin https://github.com/EdgeVector/lastdb.git
  git -C "$SRC" fetch -q --depth 1 origin "$PIN"
  git -C "$SRC" checkout -q --detach FETCH_HEAD
fi
HEAD=$(git -C "$SRC" rev-parse HEAD)
if [[ "$HEAD" != "$PIN" ]]; then
  echo "lastdb checkout is $HEAD, not $PIN"
  exit 1
fi
echo "lastdb $PIN"

cd "$SRC"
rustup target add aarch64-apple-ios-sim aarch64-apple-ios

SIM_SDK=$(xcrun --sdk iphonesimulator --show-sdk-path)
IOS_SDK=$(xcrun --sdk iphoneos --show-sdk-path)
TARGET_MODE="${LAST_SOCIAL_TARGET:-simulator}"

# Host work runs beside the iOS build, in its own target directory, so the two
# do not wait on one cargo lock: a standalone UniFFI CLI (it reads the library's
# metadata, so it needs no host build of LastDB), then the loopback relay and the
# node CLI that the simulator proof uses. The device-release build needs only
# the UniFFI CLI.
UNIFFI=$(awk '/^name = "uniffi"$/ { getline; gsub(/version = |"/, ""); print; exit }' "$SRC/Cargo.lock")
if [[ -z "$UNIFFI" ]]; then
  echo "Cargo.lock names no uniffi version"
  exit 1
fi
TOOL="$BUILD/uniffi-cli"
mkdir -p "$TOOL/src"
cat > "$TOOL/Cargo.toml" << EOF
[package]
name = "uniffi-cli"
version = "0.0.0"
edition = "2021"
publish = false

[[bin]]
name = "uniffi-bindgen"
path = "src/main.rs"

[dependencies]
uniffi = { version = "=$UNIFFI", features = ["cli"] }

[workspace]
EOF
printf 'fn main() {\n    uniffi::uniffi_bindgen_main();\n}\n' > "$TOOL/src/main.rs"
# LastDB's lock file pins the versions the CLI shares with it; cargo drops the rest.
cp "$SRC/Cargo.lock" "$TOOL/Cargo.lock"
HOST_TARGET="$BUILD/target-host"
HOST_LOG="$BUILD/host-build.log"
TOOLS_LOG="$BUILD/host-tools.log"
# The UniFFI CLI first: the bindings wait for it. The relay and the node CLI
# follow in the same target directory (cargo's lock orders them) and are only
# needed at the end, so the app can build while they compile.
(
  unset SDKROOT
  CARGO_TARGET_DIR="$HOST_TARGET" cargo build --manifest-path "$TOOL/Cargo.toml" --bin uniffi-bindgen
) > "$HOST_LOG" 2>&1 &
HOST_PID=$!
TOOLS_PID=""
if [[ "$TARGET_MODE" != "device-release" ]]; then
  (
    set -e
    unset SDKROOT
    CARGO_TARGET_DIR="$HOST_TARGET" cargo build -p reference_relay --locked --bin reference_relay
    CARGO_TARGET_DIR="$HOST_TARGET" cargo build -p lastdb_node --locked --bin lastdb
  ) > "$TOOLS_LOG" 2>&1 &
  TOOLS_PID=$!
fi
wait_for() {
  local pid=$1
  local log=$2
  if ! wait "$pid"; then
    tail -n 80 "$log"
    echo "the host build failed"
    exit 1
  fi
  grep -E 'Finished' "$log" || true
}
wait_host() {
  wait_for "$HOST_PID" "$HOST_LOG"
}

if [[ "$TARGET_MODE" == "device-release" ]]; then
  SDKROOT="$IOS_SDK" cargo build -p lastdb_ffi --features embedded --locked --release --target aarch64-apple-ios
  # The bindings below are generated from this library.
  SIM_LIB="$CARGO_TARGET_DIR/aarch64-apple-ios/release/liblastdb_ffi.a"
  if [[ ! -s "$SIM_LIB" ]]; then
    echo "the device static library is missing"
    exit 1
  fi
elif [[ "$TARGET_MODE" == "simulator" ]]; then
  SDKROOT="$SIM_SDK" cargo build -p lastdb_ffi --features embedded --locked --target aarch64-apple-ios-sim
  SIM_LIB="$CARGO_TARGET_DIR/aarch64-apple-ios-sim/debug/liblastdb_ffi.a"
  if [[ ! -s "$SIM_LIB" ]]; then
    echo "the simulator static library is missing"
    exit 1
  fi
else
  echo "LAST_SOCIAL_TARGET is simulator or device-release"
  exit 1
fi

DEVICE_LIB=""
# LAST_SOCIAL_DEVICE_SLICE=0 skips the device slice. The simulator proof does not link it.
if [[ "$TARGET_MODE" == "device-release" ]]; then
  echo "device-release: the simulator XCFramework is not built"
elif [[ "${LAST_SOCIAL_DEVICE_SLICE:-1}" == "0" ]]; then
  echo "device slice skipped"
elif SDKROOT="$IOS_SDK" cargo build -p lastdb_ffi --features embedded --locked --target aarch64-apple-ios; then
  DEVICE_LIB="$CARGO_TARGET_DIR/aarch64-apple-ios/debug/liblastdb_ffi.a"
  if [[ ! -s "$DEVICE_LIB" ]]; then
    DEVICE_LIB=""
  fi
else
  echo "aarch64-apple-ios static library was not built; the proof uses the simulator slice"
fi

wait_host
SWIFT="$BUILD/swift"
rm -rf "$SWIFT"
mkdir -p "$SWIFT"
"$HOST_TARGET/debug/uniffi-bindgen" \
  generate --language swift --out-dir "$SWIFT" --no-format \
  "$SIM_LIB"
if [[ ! -s "$SWIFT/lastdb_ffi.swift" ]]; then
  echo "Swift bindings were not generated"
  ls -la "$SWIFT" || true
  exit 1
fi
if ! grep -q 'catchUpInProcess' "$SWIFT/lastdb_ffi.swift"; then
  echo "Swift bindings do not contain catchUpInProcess"
  exit 1
fi
for symbol in \
  recoveryPhrase \
  confirmRecoveryPhrase \
  createDatabase \
  listDatabases \
  putRecord \
  getRecord \
  listRecords \
  readOriginal \
  readInline \
  restoreFromRecoveryPhrase \
  pairingScan \
  pairingPoll \
  pairingCommit \
  pairingCancel \
  openPaired \
  expiresMs \
  deviceId \
  recordJson \
  inlineFile \
  mediaType
do
  if ! grep -q "$symbol" "$SWIFT/lastdb_ffi.swift"; then
    echo "Swift bindings do not contain $symbol"
    exit 1
  fi
done
# `open` is a Swift keyword, so the declaration may be `func `open``.
if ! grep -E -q 'func `?open`?\(' "$SWIFT/lastdb_ffi.swift"; then
  echo "Swift bindings do not contain Node.open"
  exit 1
fi

HEADER=$(find "$SWIFT" -maxdepth 1 -name '*.h' -print -quit)
if [[ -z "$HEADER" ]]; then
  echo "the FFI header was not generated"
  exit 1
fi
MODULE=$(python3 - "$SWIFT/lastdb_ffi.swift" << 'PY'
import pathlib, re, sys
text = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
names = re.findall(r"(?m)^(?:@[A-Za-z]+ )*(?:public |internal )?import\s+(\w+)", text)
names = [name for name in names if name not in ("Foundation", "os")]
if not names:
    raise SystemExit("the generated Swift has no FFI import")
print(names[0])
PY
)
HEADER_NAME=$(basename "$HEADER")
GENERATED_MAP=$(find "$SWIFT" -maxdepth 1 -name '*.modulemap' -print -quit)
if [[ -n "$GENERATED_MAP" && "$(basename "$GENERATED_MAP")" != "module.modulemap" ]]; then
  mv "$GENERATED_MAP" "$SWIFT/module.modulemap"
fi
if [[ ! -s "$SWIFT/module.modulemap" ]]; then
  cat > "$SWIFT/module.modulemap" << EOF
module $MODULE {
    header "$HEADER_NAME"
    export *
}
EOF
fi
# One map only. A second copy of the same module makes the Swift import fail.
find "$SWIFT" -maxdepth 1 -name '*.modulemap' ! -name 'module.modulemap' -delete
echo "Swift bindings generated"

if [[ "$TARGET_MODE" == "device-release" ]]; then
  cp "$SIM_LIB" "$BUILD/liblastdb_ffi-device.a"
  echo "device library $BUILD/liblastdb_ffi-device.a"
  exit 0
fi

HEADERS="$BUILD/headers"
rm -rf "$HEADERS"
mkdir -p "$HEADERS"
cp "$SWIFT"/*.h "$HEADERS/"
cp "$SWIFT/module.modulemap" "$HEADERS/"

XC="$BUILD/LastDBFFI.xcframework"
rm -rf "$XC"
ARGS=(-create-xcframework -library "$SIM_LIB" -headers "$HEADERS")
if [[ -n "$DEVICE_LIB" ]]; then
  ARGS+=(-library "$DEVICE_LIB" -headers "$HEADERS")
fi
ARGS+=(-output "$XC")
xcodebuild "${ARGS[@]}"

SLICE="$XC/ios-arm64-simulator/liblastdb_ffi.a"
if [[ ! -s "$SLICE" ]]; then
  echo "the XCFramework has no simulator slice"
  exit 1
fi
ln -sfn "$SLICE" "$BUILD/liblastdb_ffi-sim.a"
echo "XCFramework $XC"
# LAST_SOCIAL_PREBUILD_APP=1 builds the app and its proof bundle for the simulator
# while the host tools finish, with the derived data path and settings proof.sh uses,
# so the proof's first `xcodebuild test` finds them built.
if [[ "${LAST_SOCIAL_PREBUILD_APP:-0}" == "1" && -s "$BUILD/simulators" ]]; then
  xcodebuild build-for-testing \
    -project "$ROOT/ios/LastSocial.xcodeproj" \
    -scheme LastSocial \
    -destination "platform=iOS Simulator,id=$(head -n 1 "$BUILD/simulators")" \
    -destination-timeout 180 \
    -derivedDataPath "$BUILD/DerivedData" \
    CODE_SIGN_STYLE=Manual \
    CODE_SIGN_IDENTITY=- \
    CODE_SIGNING_ALLOWED=YES \
    CODE_SIGNING_REQUIRED=NO \
    -quiet
  echo "app built for testing"
fi
if [[ -n "$TOOLS_PID" ]]; then
  wait_for "$TOOLS_PID" "$TOOLS_LOG"
fi
# The host tools were built beside the iOS library. They sit in ios/build/bin,
# outside the cargo tree, so CI can cache the outputs alone and skip cargo when
# the pin did not move. The node CLI shows the pairing QR code (`lastdb pair qr`).
mkdir -p "$BUILD/bin"
for tool in reference_relay lastdb; do
  if [[ ! -s "$HOST_TARGET/debug/$tool" ]]; then
    echo "the host build did not leave $tool"
    exit 1
  fi
  cp "$HOST_TARGET/debug/$tool" "$BUILD/bin/$tool"
done
echo "reference relay $BUILD/bin/reference_relay"
echo "lastdb CLI $BUILD/bin/lastdb"
if [[ -n "$DEVICE_LIB" ]]; then
  echo "device slice: unsigned aarch64-apple-ios"
else
  echo "device slice: not built"
fi
