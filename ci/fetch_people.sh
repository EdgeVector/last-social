#!/usr/bin/env bash
# Fetch People from the PROD App Registry (same logic as EdgeVector/.github app-dependency).
set -euo pipefail

readonly GITHUB_ACTIONS_SHA=d449647f04e8ff727484074a7ec23053bc2d6d7e
root="$RUNNER_TEMP/edgevector-github"
if [ ! -d "$root/.git" ]; then
  env -u GH_TOKEN -u GITHUB_TOKEN git clone --filter=blob:none \
    https://github.com/EdgeVector/.github.git "$root"
fi
git -C "$root" fetch --depth 1 origin "$GITHUB_ACTIONS_SHA"
git -C "$root" checkout --detach "$GITHUB_ACTIONS_SHA"

bash "$root/lastdb_contract/install.sh"

contract_venv="${RUNNER_TEMP}/lastdb-contract-venv"
py="$contract_venv/bin/python3"
test -x "$py"
export PATH="$contract_venv/bin:$PATH"

out="$RUNNER_TEMP/people-fetch.out"
: >"$out"
GITHUB_OUTPUT="$out" "$py" "$root/app-dependency/fetch.py" \
  --app-id people \
  --path people-source \
  --channel next \
  --api-version "$(jq -er '.app_api_version' lastdb-app.json)"

# Map fetch outputs into PEOPLE_* for this step and later steps.
# GITHUB_ENV alone is next-step only; gates_prepare reads PEOPLE_SHA in-process.
while IFS= read -r line; do
  [[ "$line" == *=* ]] || continue
  key="${line%%=*}"
  val="${line#*=}"
  case "$key" in
    sha) key=PEOPLE_SHA ;;
    version) key=PEOPLE_VERSION ;;
    path) key=PEOPLE_PATH ;;
    range) key=PEOPLE_RANGE ;;
    source) key=PEOPLE_SOURCE_URL ;;
    sha256) key=PEOPLE_SHA256 ;;
    *) continue ;;
  esac
  echo "$key=$val" >>"${GITHUB_ENV:?}"
  export "$key=$val"
done <"$out"
test -n "${PEOPLE_SHA:-}"
test -n "${PEOPLE_VERSION:-}"
