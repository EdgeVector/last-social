#!/usr/bin/env bash
# Product gate command for app-lastdb-gates (LastDB already on PATH).
set -euo pipefail

test -n "${LASTDB_BIN:-}"
test -x "$LASTDB_BIN/lastdb"
test -x "$LASTDB_BIN/lastdbd"
test -x "$LASTDB_BIN/reference_relay"
test -n "${PEOPLE_SOURCE:-}"

export PATH="$LASTDB_BIN:$PATH"
# macOS: /tmp and often $TMPDIR are symlinks; lastdb refuses those path components.
work="$(cd "${RUNNER_TEMP:?}" && pwd -P)"
export XDG_STATE_HOME="${XDG_STATE_HOME:-$work/lastdb-state}"
export PYTHONPYCACHEPREFIX="${PYTHONPYCACHEPREFIX:-$work/pycache}"
mkdir -p "$XDG_STATE_HOME" "$PYTHONPYCACHEPREFIX"
export TMPDIR="$work"
export LASTDB_RELEASE_VERSION="${LASTDB_VERSION:?}"
export LASTDB_SOURCE_COMMIT="${LASTDB_REVISION:?}"
export LASTDB_CHANNEL="${LASTDB_CHANNEL:?}"

python3 -B ci/proof.py
