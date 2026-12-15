#!/usr/bin/env bash
# Product gate command for app-lastdb-gates (LastDB already on PATH).
set -euo pipefail

test -n "${LASTDB_BIN:-}"
test -x "$LASTDB_BIN/lastdb"
test -x "$LASTDB_BIN/lastdbd"
test -x "$LASTDB_BIN/reference_relay"
test -n "${PEOPLE_SOURCE:-}"

export PATH="$LASTDB_BIN:$PATH"
export XDG_STATE_HOME="${XDG_STATE_HOME:-$RUNNER_TEMP/lastdb-state}"
export PYTHONPYCACHEPREFIX="${PYTHONPYCACHEPREFIX:-$RUNNER_TEMP/pycache}"
export LASTDB_RELEASE_VERSION="${LASTDB_VERSION:?}"
export LASTDB_SOURCE_COMMIT="${LASTDB_REVISION:?}"
export LASTDB_CHANNEL="${LASTDB_CHANNEL:?}"

python3 -B ci/proof.py
