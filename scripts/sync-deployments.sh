#!/usr/bin/env bash
# Merge every <pack>/dist/last_deploy.json (written by deploy.sh) into
# deployments.json under the requested env axis. Idempotent — safe to re-run
# if a deploy half-finished.
#
# Writes the policy address to both `policy` and `policyData`. newton-cli reads
# the address from `policyData` and rejects the whole file if one entry lacks
# it. An entry without `policy` still holds a pre-0.7 oracle address.
#
# Usage:
#   ./scripts/sync-deployments.sh --env stagef    # required: which env this batch targets
#
# The env arg is REQUIRED — `deployments.json` is keyed by (pack, chainId, env)
# and there's no safe default. If a deploy run targeted Sepolia + stagef, pass
# `--env stagef`. Each `<pack>/dist/last_deploy.json` snapshot is written by
# deploy.sh and carries the chainId the deploy ran with; the env axis here is
# the AVS-side environment that pairs with it.

set -euo pipefail

env=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --env) env="${2:?--env requires a value (stagef|prod)}"; shift 2 ;;
    -h|--help) sed -n '2,17p' "$0"; exit 0 ;;
    *) echo "unknown flag: $1" >&2; exit 2 ;;
  esac
done

if [[ -z "$env" ]]; then
  echo "ERROR: --env is required (stagef|prod)" >&2
  exit 2
fi
if [[ "$env" != "stagef" && "$env" != "prod" ]]; then
  echo "ERROR: --env must be 'stagef' or 'prod', got: $env" >&2
  exit 2
fi

deployments_path="./deployments.json"
if [[ ! -f "$deployments_path" ]]; then
  echo "ERROR: $deployments_path not found" >&2
  exit 1
fi

snapshots=()
for snap in */dist/last_deploy.json; do
  [[ -f "$snap" ]] || continue
  snapshots+=("$snap")
done

if [[ ${#snapshots[@]} -eq 0 ]]; then
  echo "no <pack>/dist/last_deploy.json snapshots found — run \`pnpm run deploy <pack> --env <env> --chain <chainId>\` first" >&2
  exit 1
fi

echo "merging ${#snapshots[@]} snapshot(s) into $deployments_path under env=$env"
for s in "${snapshots[@]}"; do echo "  - $s"; done

node - "$deployments_path" "$env" "${snapshots[@]}" <<'NODE'
const fs = require("fs");
const [, , depPath, env, ...snapPaths] = process.argv;

const dep = JSON.parse(fs.readFileSync(depPath, "utf8"));
dep.packs = dep.packs || {};

const dateOnly = (iso) => (iso || "").slice(0, 10);

// Validate every snapshot's `env` matches the requested --env BEFORE merging
// any of them. A mismatch means deploy.sh ran the pack against a different
// env, then someone called sync with the wrong --env (or a stale
// `<pack>/dist/last_deploy.json` from a prior cell got picked up without
// being overwritten by a successful deploy on the requested env).
// Fail-closed protects deployments.json from cross-env corruption.
const mismatches = [];
const missingEnv = [];
const missingPolicy = [];
for (const path of snapPaths) {
  const s = JSON.parse(fs.readFileSync(path, "utf8"));
  if (!s.env) {
    missingEnv.push(`${path} (snapshot has no \`env\` field — was it written by an old deploy script? Re-run \`pnpm run deploy\` for this pack to rewrite under the new schema.)`);
    continue;
  }
  if (!/^0x[0-9a-fA-F]{40}$/.test(s.policy || "") || !s.policyCids?.wasmCid || !s.policyCids?.policyCodeHash) {
    missingPolicy.push(`${path} (needs \`policy\`, \`wasmCid\` and \`policyCodeHash\`; a snapshot with no \`policy\` is from before protocol 0.7: delete it)`);
  }
  if (s.env !== env) {
    mismatches.push(`${path}: snapshot env="${s.env}" but --env="${env}"`);
  }
}
if (mismatches.length || missingEnv.length || missingPolicy.length) {
  console.error("ERROR: snapshot/--env validation failed:");
  for (const m of mismatches) console.error(`  ${m}`);
  for (const m of missingEnv) console.error(`  ${m}`);
  for (const m of missingPolicy) console.error(`  ${m}`);
  console.error();
  console.error("Refusing to merge — would corrupt deployments.json.");
  console.error("Fix for a wrong env: re-run \`pnpm run deploy <pack> --env <correct-env> --chain <chainId>\`");
  console.error("for the affected packs so their snapshot is rewritten under the right env,");
  console.error("then re-run \`pnpm run deploy:sync --env <correct-env>\`.");
  process.exit(2);
}

for (const path of snapPaths) {
  const s = JSON.parse(fs.readFileSync(path, "utf8"));
  const { pack, chainId, policy, policyCids, deployedAt } = s;
  const cidsBlock = policyCids || {};
  dep.packs[pack] = dep.packs[pack] || {};
  dep.packs[pack][chainId] = dep.packs[pack][chainId] || {};
  const prev = dep.packs[pack][chainId][env] || {};
  const newWasmCid = cidsBlock.wasmCid;
  // Carry the cell's superseded-cid history forward, and when this deploy
  // changes the wasmCid, record the one it replaced (newest first, deduped).
  // The composite builder's historical-pin path reads this set to bind a pinned
  // (address, cid) to a module's identity — see composite-pack.ts.
  const history = Array.isArray(prev.priorWasmCids) ? [...prev.priorWasmCids] : [];
  if (prev.wasmCid && prev.wasmCid !== newWasmCid) {
    history.unshift(prev.wasmCid);
  }
  // Dedup (newest-first wins) and drop the now-current cid: a redeploy can
  // revert to a previously-superseded cid, which must not appear in both.
  const priorWasmCids = [...new Set(history)].filter((c) => c !== newWasmCid);
  const next = {
    policy,
    policyData: policy,
    wasmCid: newWasmCid,
    ...(priorWasmCids.length ? { priorWasmCids } : {}),
    policyCodeHash: cidsBlock.policyCodeHash,
    deployedAt: dateOnly(deployedAt) || prev.deployedAt,
  };
  dep.packs[pack][chainId][env] = next;
  console.error(`  merged ${pack}@${chainId}/${env}: policy=${policy}`);
}

const tmp = depPath + ".tmp";
fs.writeFileSync(tmp, JSON.stringify(dep, null, 2) + "\n");
fs.renameSync(tmp, depPath);
console.error(`wrote ${depPath}`);
NODE

echo "done"
