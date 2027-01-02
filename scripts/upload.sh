#!/usr/bin/env bash
# Build a single pack's WASM and upload its files to one environment's gateway.
# Writes <pack>/dist/{policy.wasm, policy.wasm.stamp, policy_cids.json}.
# No onchain calls.
#
# Usage:
#   pnpm run upload <pack> --env <stagef|prod> --chain <chainId>
#   pnpm run upload <pack> --env prod --chain 1 --force             # rebuild WASM even if the stamp matches
#   pnpm run upload <pack> --env prod --chain 1 --env-file <path>   # default: .env.deploy.local.<env>
#
# `pnpm run deploy` runs this first, so call it directly only to publish files
# without deploying. Each gateway has its own file store, so upload to every
# environment the pack is used in. The same bytes get the same CID everywhere.
#
# The WASM is rebuilt only when <pack>/dist/policy.wasm.stamp does not match
# the SHA-256 of (policy.js + newton-provider.wit + jco --version + flags).
# That keeps one wasmCid per pack across all chains and environments.
#
# Requires: jco and newton-cli 0.7.7 or later on PATH; PRIVATE_KEY in the env
# file, which signs the gateway requests.

set -euo pipefail

cd "$(dirname "$0")/.."

# shellcheck source=lib/packs.sh
source "$(dirname "$0")/lib/packs.sh"

force=0
env=""
chain_id=""
env_file=""
pack=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --force) force=1; shift ;;
    --env) env="${2:?--env requires a value (stagef|prod)}"; shift 2 ;;
    --chain) chain_id="${2:?--chain requires a chainId}"; shift 2 ;;
    --env-file) env_file="${2:?--env-file requires a path}"; shift 2 ;;
    -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
    --*) echo "unknown flag: $1" >&2; exit 2 ;;
    *)
      [[ -n "$pack" ]] && { echo "ERROR: only one pack at a time. Got: $pack and $1" >&2; exit 2; }
      pack="$1"; shift ;;
  esac
done

if [[ -z "$pack" ]]; then
  echo "ERROR: pack name required (e.g. \`pnpm run upload balancer --env stagef --chain 11155111\`)" >&2
  echo "Known packs: ${ALL_PACKS[*]%%:*}" >&2
  exit 2
fi

if ! pkg=$(resolve_pkg "$pack"); then
  echo "ERROR: unknown pack '$pack'. Known: ${ALL_PACKS[*]%%:*}" >&2
  exit 2
fi

if [[ "$env" != "stagef" && "$env" != "prod" ]]; then
  echo "ERROR: --env must be 'stagef' or 'prod', got: '$env'" >&2
  exit 2
fi
if ! [[ "$chain_id" =~ ^[1-9][0-9]*$ ]]; then
  echo "ERROR: --chain must be a decimal chainId, got: '$chain_id'" >&2
  exit 2
fi

env_file="${env_file:-.env.deploy.local.$env}"
if [[ ! -f "$env_file" ]]; then
  echo "ERROR: env file not found: $env_file (needs PRIVATE_KEY)" >&2
  exit 1
fi
# shellcheck disable=SC1090
set -a; . "$env_file"; set +a
: "${PRIVATE_KEY:?PRIVATE_KEY missing from $env_file}"
# newton-cli lets GATEWAY_URL override --env and --chain, and also reads it from these two files.
if [[ -n "${GATEWAY_URL+set}" ]] || grep -qsE '^[[:space:]]*(export[[:space:]]+)?GATEWAY_URL[[:space:]]*=' .env "$HOME/.newton/.env"; then
  echo "ERROR: GATEWAY_URL is set in the shell, $env_file, .env or ~/.newton/.env." >&2
  echo "       It would send the upload to a different gateway than --env $env --chain $chain_id. Remove it." >&2
  exit 1
fi
export CHAIN_ID="$chain_id"
export DEPLOYMENT_ENV="$env"

log="./$pack/deployment.log"

LAST_RUN_OUT=""
cleanup() {
  if [[ -n "${LAST_RUN_OUT:-}" && -f "$LAST_RUN_OUT" ]]; then
    rm -f "$LAST_RUN_OUT"
  fi
}
trap cleanup EXIT

run() {
  if [[ -n "${LAST_RUN_OUT:-}" && -f "$LAST_RUN_OUT" ]]; then
    rm -f "$LAST_RUN_OUT"
  fi
  LAST_RUN_OUT=$(mktemp)
  local rc=0
  "$@" >"$LAST_RUN_OUT" 2>&1 || rc=$?
  # deployment.log is committed, and an RPC URL in a CLI error can hold a provider key.
  sed -E 's#(https?|wss?)://[^[:space:]")]+#<redacted url>#g' "$LAST_RUN_OUT" | tee -a "$log"
  return "$rc"
}

# Compute a content-addressed cache stamp for the WASM artifact. Inputs:
# policy.js bytes, newton-provider.wit bytes, jco version, componentize
# flag set. SHA-256 over the concatenation. Used in lieu of file mtimes
# (which are easily lied to).
wasm_cache_stamp() {
  local p=$1
  {
    shasum -a 256 "$p/policy.js" "$p/newton-provider.wit" 2>/dev/null
    jco --version 2>/dev/null
    echo "componentize-flags: --disable http --disable random --disable fetch-event --disable stdio"
  } | shasum -a 256 | awk '{print $1}'
}

mkdir -p "./$pack/dist"

wasm="./$pack/dist/policy.wasm"
stamp="./$pack/dist/policy.wasm.stamp"
current_stamp=$(wasm_cache_stamp "./$pack")
needs_componentize=0
if [[ ! -f "$wasm" || ! -f "$stamp" ]]; then
  needs_componentize=1
elif [[ "$current_stamp" != "$(cat "$stamp")" ]]; then
  needs_componentize=1
fi

if [[ "$needs_componentize" -eq 1 || "$force" -eq 1 ]]; then
  echo "=== $(date) :: $pack jco componentize ===" | tee -a "$log"
  jco componentize "./$pack/policy.js" \
    --wit "./$pack/newton-provider.wit" \
    -n newton-provider \
    --disable http --disable random --disable fetch-event --disable stdio \
    -o "$wasm"
  echo "$current_stamp" > "$stamp"
else
  echo "=== $(date) :: $pack policy.wasm is up-to-date (cache stamp matches) — reusing ===" | tee -a "$log"
fi

# upload-cids reads these files from dist/, so mirror the sources there first.
# secrets_schema.json is deliberately NOT mirrored - it is passed explicitly below via --secrets-schema-file.
echo "=== $(date) :: $pack sync source artifacts -> dist ===" | tee -a "$log"
for f in policy.rego params_schema.json policy_metadata.json; do
  if [[ ! -f "./$pack/$f" ]]; then
    echo "ERROR: ./$pack/$f missing - upload-cids needs it in dist/" >&2
    exit 1
  fi
  cp -f "./$pack/$f" "./$pack/dist/$f"
done

echo "=== $(date) :: $pack upload-cids ($env/$chain_id) ===" | tee -a "$log"
run newton-cli policy-files upload-cids \
  -d "./$pack/dist" \
  --entrypoint "$pkg.allow" \
  --secrets-schema-file "./$pack/secrets_schema.json" \
  -o "./$pack/dist/policy_cids.json"

echo "=== $(date) :: $pack UPLOAD DONE ===" | tee -a "$log"
echo "wrote ./$pack/dist/policy_cids.json" | tee -a "$log"
