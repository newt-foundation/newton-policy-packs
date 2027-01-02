#!/usr/bin/env bash
# Publish a single pack's NewtonPolicy to a specific (chainId, env) cell.
# Runs upload.sh for the same cell, then newton-cli policy deploy, and writes a
# <pack>/dist/last_deploy.json snapshot for sync-deployments.sh.
#
# The policy carries the pack's reference policy.rego and its WASM CID, neither
# of which can change after the deploy. Params are set by whoever binds it.
# Curators can bind this address or deploy their own copy.
#
# Usage:
#   pnpm run deploy <pack> --env <stagef|prod> --chain <chainId>
#   pnpm run deploy <pack> --env prod --chain 1 --allow-mainnet      # gated
#   pnpm run deploy <pack> --env-file <path>                         # env override
#
# Run ONCE per (pack, chainId, env) cell. The address is derived from the
# pack's files and the deployer, so deploying the same files from the same
# account twice fails with Create2Failed: the policy is already there.
#
# Requires .env.deploy.local.<env> with PRIVATE_KEY and RPC_URL_<chainId>.
#
# Mainnet gate (frozen rule 6): every chain except Sepolia (11155111) and
# Base Sepolia (84532) is refused unless --allow-mainnet is passed AND NEWTON_ALLOW_MAINNET_DEPLOY=1
# AND NEWTON_ALLOW_MAINNET_DEPLOY_FLAG=1. Three distinct signals, defense
# in depth across CLI flag and two env vars.

set -euo pipefail

cd "$(dirname "$0")/.."

# shellcheck source=lib/packs.sh
source "$(dirname "$0")/lib/packs.sh"

env=""
env_set=0
chain_id=""
chain_set=0
env_file=""
allow_mainnet=0
pack=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --env)
      [[ "$env_set" -eq 1 ]] && { echo "ERROR: --env passed more than once" >&2; exit 2; }
      env="${2:?--env requires a value (stagef|prod)}"; env_set=1; shift 2 ;;
    --chain)
      [[ "$chain_set" -eq 1 ]] && { echo "ERROR: --chain passed more than once" >&2; exit 2; }
      chain_id="${2:?--chain requires a chainId}"; chain_set=1; shift 2 ;;
    --allow-mainnet) allow_mainnet=1; shift ;;
    --env-file) env_file="${2:?--env-file requires a path}"; shift 2 ;;
    -h|--help) sed -n '2,24p' "$0"; exit 0 ;;
    --*) echo "unknown flag: $1" >&2; exit 2 ;;
    *)
      [[ -n "$pack" ]] && { echo "ERROR: only one pack at a time. Got: $pack and $1" >&2; exit 2; }
      pack="$1"; shift ;;
  esac
done

if [[ -z "$pack" ]]; then
  echo "ERROR: pack name required (e.g. \`pnpm run deploy balancer --env stagef --chain 11155111\`)" >&2
  echo "Known packs: ${ALL_PACKS[*]%%:*}" >&2
  exit 2
fi
if [[ -z "$env" ]]; then
  echo "ERROR: --env is required (stagef|prod)" >&2
  exit 2
fi
if [[ "$env" != "stagef" && "$env" != "prod" ]]; then
  echo "ERROR: --env must be 'stagef' or 'prod', got: $env" >&2
  exit 2
fi
if [[ -z "$chain_id" ]]; then
  echo "ERROR: --chain <chainId> is required (decimal, e.g. 11155111)" >&2
  exit 2
fi
# Reject leading zeros (other than literal "0") so `01` and `08453` cannot
# slip past the mainnet gate as different string-form values that bash's
# `case` pattern-match would treat as distinct from `1` and `8453`.
if ! [[ "$chain_id" =~ ^(0|[1-9][0-9]*)$ ]]; then
  echo "ERROR: --chain must be a canonical decimal chainId (no leading zeros), got: $chain_id" >&2
  exit 2
fi

# Resolve pack -> rego_package.
if ! pkg=$(resolve_pkg "$pack"); then
  echo "ERROR: unknown pack '$pack'. Known: ${ALL_PACKS[*]%%:*}" >&2
  exit 2
fi

# Mainnet deploy gate. Pre-audit, every chain except the two testnets is
# off-limits, so a mainnet that newton-cli adds later is gated too. The Shield contract is non-upgradeable and any
# mainnet deploy is irreversible, so failing closed here is the only safe
# default.
#
# THREE distinct signals required for a mainnet deploy. Defense-in-depth so
# that a stray CI job, single forgotten environment variable, or accidentally-
# quoted flag can't slip a deploy through:
#   1. --allow-mainnet flag         (CLI, intentional operator action)
#   2. NEWTON_ALLOW_MAINNET_DEPLOY=1      (env, set by the operator)
#   3. NEWTON_ALLOW_MAINNET_DEPLOY_FLAG=1 (env, set by the operator)
#
# Both env vars are required at the gate boundary. Setting only one is the
# common accident vector; setting both deliberately is the operator's
# explicit acknowledgement. Preserves the two-env-var contract from PR #57
# across the pre-PR-#60 script split (now collapsed into one deploy.sh).
case "$chain_id" in
  11155111|84532) ;;
  *)
    if [[ "$allow_mainnet" -ne 1 ]] || \
       [[ "${NEWTON_ALLOW_MAINNET_DEPLOY:-}" != "1" ]] || \
       [[ "${NEWTON_ALLOW_MAINNET_DEPLOY_FLAG:-}" != "1" ]]; then
      echo "ERROR: chain $chain_id is not a supported testnet — refusing to deploy. Mainnet requires ALL THREE:" >&2
      echo "       --allow-mainnet (CLI), NEWTON_ALLOW_MAINNET_DEPLOY=1 (env), NEWTON_ALLOW_MAINNET_DEPLOY_FLAG=1 (env)." >&2
      echo "       Mainnet deploys are gated on the Shield audit (NEWT-1419) clearing. Until then, only testnets (11155111, 84532) are allowed." >&2
      exit 2
    fi
    echo "WARNING: deploying to chain $chain_id, which is not Sepolia or Base Sepolia. Press Ctrl+C in the next 5 seconds to abort." >&2
    sleep 5
    ;;
esac

if [[ -z "$env_file" ]]; then
  env_file=".env.deploy.local.$env"
fi
if [[ ! -f "$env_file" ]]; then
  echo "ERROR: env file not found: $env_file" >&2
  echo "       create it with (PRIVATE_KEY, RPC_URL_<chainId>)" >&2
  exit 1
fi
# shellcheck disable=SC1090
set -a; . "$env_file"; set +a

# Resolve RPC_URL from RPC_URL_<chainId>. Indirect expansion lets a single
# env file hold endpoints for every supported chain.
rpc_var="RPC_URL_${chain_id}"
RPC_URL="${!rpc_var:-}"
if [[ -z "$RPC_URL" ]]; then
  echo "ERROR: $rpc_var missing from $env_file" >&2
  echo "       add a line: $rpc_var=https://… for chain $chain_id" >&2
  exit 1
fi
# The log redaction matches on the scheme, so a URL without one could leak its key.
if ! [[ "$RPC_URL" =~ ^https?:// ]]; then
  echo "ERROR: $rpc_var must start with http:// or https://" >&2
  exit 1
fi
export RPC_URL
export CHAIN_ID="$chain_id"
export DEPLOYMENT_ENV="$env"

: "${PRIVATE_KEY:?PRIVATE_KEY missing from $env_file}"

snapshot="./$pack/dist/last_deploy.json"
# If this deploy fails, sync must not pick up the previous one.
rm -f "$snapshot"

./scripts/upload.sh "$pack" --env "$env" --chain "$chain_id" --env-file "$env_file"
cids="./$pack/dist/policy_cids.json"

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

echo "=== $(date) :: $pack policy deploy ($env/$chain_id) ===" | tee -a "$log"
run newton-cli policy deploy --policy-cids "$cids"

# RUST_LOG=warn hides the first form. The second is in the next-step JSON, which is always printed.
POLICY_ADDR=$(grep -Eo '(Policy deployed successfully at address: |"policy": ")0x[a-fA-F0-9]{40}' "$LAST_RUN_OUT" | grep -Eo '0x[a-fA-F0-9]{40}' | head -1 || true)
if [[ -z "${POLICY_ADDR:-}" ]]; then
  echo "ERROR: newton-cli succeeded, but its output above has no policy address. The policy is" >&2
  echo "       probably deployed, and $snapshot was not written." >&2
  exit 1
fi

echo "=== $(date) :: $pack DEPLOY DONE ($env/$chain_id) ===" | tee -a "$log"
echo "$pack POLICY=$POLICY_ADDR" | tee -a "$log"

# Emit a machine-readable snapshot so sync-deployments.sh can rebuild
# deployments.json without re-running deploys. Snapshot carries env so
# sync-deployments validates against --env (PR #58 cross-env corruption
# protection).
deployed_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
git_commit=$(git rev-parse HEAD 2>/dev/null || echo "")
node - "$pack" "$pkg" "$CHAIN_ID" "$DEPLOYMENT_ENV" "$POLICY_ADDR" \
  "$cids" "$deployed_at" "$git_commit" "$snapshot" <<'NODE'
const fs = require("fs");
const [pack, pkg, chainId, env, policy, cidsPath, deployedAt, txCommit, out] = process.argv.slice(2);
const cids = JSON.parse(fs.readFileSync(cidsPath, "utf8"));
const snap = { pack, package: pkg, chainId, env, policy, policyCids: cids, deployedAt, txCommit };
fs.writeFileSync(out, JSON.stringify(snap, null, 2) + "\n");
NODE
echo "wrote $snapshot" | tee -a "$log"
