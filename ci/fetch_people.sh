#!/usr/bin/env bash
# Fetch People from the PROD App Registry (same logic as EdgeVector/.github app-dependency).
set -euo pipefail

case "${LASTDB_CHANNEL:?}" in
  stable) PEOPLE_CHANNEL=stable ;;
  nightly) PEOPLE_CHANNEL=next ;;
  *) echo "Unsupported LastDB channel" >&2; exit 1 ;;
esac
api_version="$(jq -er '.app_api_version | select(type == "number" and . > 0 and . == floor)' lastdb-app.json)"

readonly GITHUB_ACTIONS_SHA=184ba48255da2cb6bd9276a2eb0467eee38ecda6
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
  --channel "$PEOPLE_CHANNEL" \
  --api-version "$api_version"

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
printf 'PEOPLE_CHANNEL=%s\n' "$PEOPLE_CHANNEL" >>"${GITHUB_ENV:?}"
