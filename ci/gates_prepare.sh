#!/usr/bin/env bash
# Setup for Last Social product gates (app-lastdb-gates setup-command).
# Expects LASTDB_BIN and LASTDB_REVISION from the shared workflow.
# Fetches People, builds reference_relay from the LastDB release source, installs Pillow.
set -euo pipefail

test -n "${LASTDB_BIN:-}"
test -n "${LASTDB_REVISION:-}"
[[ "$LASTDB_REVISION" =~ ^[0-9a-f]{40}$ ]]
test -x "$LASTDB_BIN/lastdb"
test -x "$LASTDB_BIN/lastdbd"

# shellcheck source=ci/fetch_people.sh
source ci/fetch_people.sh
test -n "${PEOPLE_SHA:-}"
test -n "${PEOPLE_VERSION:-}"
test -d people-source
people_abs="$(cd people-source && pwd)"
printf 'PEOPLE_SOURCE=%s\n' "$people_abs" >>"${GITHUB_ENV:?}"
export PEOPLE_SOURCE="$people_abs"

# People 4.x App Registry extract is source-only; prepare the Rust CLI when present.
# Keep cargo's target tree outside people-source: --from-checkout skips only a
# root `target/`, and rust/people-core/target alone exceeds the 32 MiB limit.
# Scope CARGO_TARGET_DIR to this subshell so reference_relay still builds into
# lastdb-source/target/release.
if [ -f people-source/scripts/registry-prepare.sh ]; then
  (
    export CARGO_TARGET_DIR="${RUNNER_TEMP:?}/people-cargo-target"
    cd people-source
    bash scripts/registry-prepare.sh
  )
  test -x people-source/dist/people
  rm -rf people-source/rust/people-core/target
fi

source="$RUNNER_TEMP/lastdb-source"
if [ ! -d "$source/.git" ]; then
  env -u GH_TOKEN -u GITHUB_TOKEN git clone --no-checkout --filter=blob:none \
    https://github.com/EdgeVector/lastdb.git "$source"
fi
git -C "$source" checkout --detach "$LASTDB_REVISION"
test "$(git -C "$source" rev-parse HEAD)" = "$LASTDB_REVISION"
test -f "$source/reference_relay/Cargo.toml"
printf 'LASTDB_SOURCE=%s\n' "$source" >>"${GITHUB_ENV:?}"
printf 'LASTDB_SOURCE_COMMIT=%s\n' "$LASTDB_REVISION" >>"${GITHUB_ENV:?}"

if [ -f "$source/rust-toolchain.toml" ]; then
  (cd "$source" && rustup toolchain install --profile minimal)
fi
(cd "$source" && rustup show active-toolchain)
(cd "$source" && env -u CARGO_TARGET_DIR cargo build --locked --release -p reference_relay --bin reference_relay)
cp -f "$source/target/release/reference_relay" "$LASTDB_BIN/reference_relay"
chmod 755 "$LASTDB_BIN/reference_relay"
test -x "$LASTDB_BIN/reference_relay"

python3 -m pip install --quiet pillow
