# Writing a composite policy

> **Newton protocol 0.7:** this page describes composites from before 0.7, with one policy that reads several oracles. On 0.7 a Shield binds a set of policies instead, each with at most one oracle, so the TypeScript here doesn't work with `@newton-xyz/vaultkit` 3. For that version, see [Policies](https://docs.newton.xyz/developers/vaults/sdk/policies).

A guide for developers who want to gate a vault action with **multiple** oracles at once — e.g. "deny unless the vault passes vaultsfyi's risk envelope AND the depositor passes chainalysis's sanctions screening." You write one Rego policy that reads several published oracles, deploy a single on-chain policy that references them, and wire it into your Shield with `@newton-xyz/policy-core`.

For the architecture and rollout history, see [`composite-policies.md`](./composite-policies.md). For a complete copy-paste example, see [`examples/composite-vaultsfyi-chainalysis/`](../examples/composite-vaultsfyi-chainalysis/). This doc is the step-by-step how-to.

## Mental model

Two on-chain contracts, deployed as a pair, are what each pack publishes:

| Contract | Holds | In `deployments.json` |
|---|---|---|
| `NewtonPolicyData` | The WASM oracle (the data source — fetches external state at eval time). Content-addressed by `wasmCid`. | `policyData` |
| `NewtonPolicy` | The Rego rules + a reference to one or more `NewtonPolicyData` addresses. | `policy` |

A **single-pack** policy is the degenerate case: one `NewtonPolicy` pointing at one `NewtonPolicyData`. A **composite** is the general case: your own `NewtonPolicy` (your Rego) pointing at **N** `NewtonPolicyData` addresses — reusing the oracles the packs already published. **You never rebuild a WASM.** You reuse `policyData` addresses; you author Rego and deploy one new `NewtonPolicy`.

```
Your composite NewtonPolicy (your Rego)
   ├─ references → vaultsfyi   policyData  0x347c9151…   (reused, published)
   ├─ references → chainalysis policyData  0x223F563c…   (reused, published)
   └─ references → redstone    policyData  0x…           (reused, published)
```

At evaluation time the AVS runs every referenced oracle WASM, **merges** their JSON outputs into one `data.wasm` blob — each oracle's output namespaced under its short pack id — then evaluates your Rego against the merged blob plus your params.

## When you want a composite vs a single pack

| Goal | Shape |
|---|---|
| Gate on exactly one pack | Single pack — deploy your own `NewtonPolicy` referencing the pack's `policyData`. No composite. |
| Gate on N packs, ALL must pass | **Composite** — author Rego over N oracles. |
| Gate on a control no published pack covers | **Composite with a custom module** - build your own oracle, construct it with `defineOracle`. See ["Composing a custom oracle"](#composing-a-custom-oracle-alongside-published-packs). |
| Different gates for `reallocate` vs `submitCap` | Out of scope — same Rego runs on every action your Shield routes. v2 question. |
| "Only call oracle B if oracle A says X" | Out of scope — every referenced oracle runs every call. Composites are AND-composition, not conditional flow. |

## Step 1 — Pick your oracles

Read the repo-root [`deployments.json`](../deployments.json) for the `(policyData, wasmCid)` of each pack you want, on your target `(chainId, env)` cell. You'll reference the `policyData` addresses at deploy time. Example (Sepolia / prod):

```
vaultsfyi   policyData  0x90ef32c7D103D5Af2A546f94BdA994BC37372017
chainalysis policyData  0x226d196d565b92952669701Fb6cb85B586706996
```

For each oracle, also read its TypeScript binding (`packages/policy-pack-<name>/src/params.ts`, `wasm-args.ts`) to know what params it accepts and what fields its WASM emits.

## Step 2 — Write your Rego

Each oracle's WASM output is namespaced under its **short pack id** (`data.wasm.vaultsfyi.*`, `data.wasm.chainalysis.*` — the Phase 0 `wrapOutput` convention). Your params are read from `data.params.params.vaultsfyi.*`. The doubled `params` is deliberate: `data.params` is the whole on-chain manifest, and your values are in its `params` field. With a single `params` every threshold is undefined, no deny rule fires, and the policy allows everything.

Start from each pack's standalone `<pack>/policy.rego` as a template for the deny rules over that oracle. **The one rewrite you must make:** each standalone pack reads its params via flat `t := data.params`; in a composite, params are namespaced — rewrite to `data.params.params.<short-id>`. The WASM-output side (`data.wasm.<short-id>.*`) is identical in both.

```rego
package my_vault_gate

import future.keywords
default allow := false

vf := data.wasm.vaultsfyi
vfp := data.params.params.vaultsfyi
ca := data.wasm.chainalysis
cap := data.params.params.chainalysis

deny contains "vaultsfyi:risk_below_floor" if {
    vf.risk_score != null
    vf.risk_score < vfp.risk_score_floor
}

deny contains "vaultsfyi:apy_spike" if vf.apy_z_score > vfp.apy_z_max

deny contains "chainalysis:sanctioned" if {
    cap.deny_on_sanctioned
    ca.sanctioned
}
```

### Fail closed

Structure `allow` so it requires every oracle's fields to be **well-formed** AND zero denies. This is what makes the composite fail closed: an oracle error payload (`{"vaultsfyi": {"error": "..."}}`) leaves the expected fields undefined, so the well-formedness probe fails and `allow` stays `false` — even though no deny rule fired against the missing data.

```rego
allow if {
    # no oracle reported an error
    not vf.error
    not ca.error
    # well-formedness probes — undefined on an error payload, so allow stays false
    is_number(vf.apy_z_score)
    is_boolean(ca.sanctioned)
    is_array(ca.risk_categories)
    risk_score_ok
    # the same for the params, since a missing one leaves its deny rule undefined
    is_number(vfp.apy_z_max)
    is_number(vfp.risk_score_floor)
    is_boolean(cap.deny_on_sanctioned)
    # no deny across either namespace
    count(deny) == 0
}

# A null score passes only with the floor off (0). A string would sort above every
# floor, so it is refused.
risk_score_ok if {
    vf.risk_score == null
    vfp.risk_score_floor == 0
}
risk_score_ok if {
    is_number(vf.risk_score)
    vf.risk_score >= 0
    vf.risk_score <= 100
}
```

The explicit `not vf.error` guards harden the invariant against a future oracle that emits an `error` field *alongside* well-formed data — the probes alone would let that through. A field that can be null, like vaultsfyi's `risk_score`, needs its own probe that says when null is acceptable, plus a `!= null` guard in the deny rule.

**Check which address the oracle looked at.** The caller supplies `wasm_args`, so nothing above ties the screened address or the rated vault to the transaction. If someone you don't trust can send intents, add a deny rule that compares the address each oracle returns, such as `ca.address`, with the one in the intent or with a fixed value in your Rego.

## Step 3 — Test with OPA

Write `policy_test.rego` with fixtures shaped like the merged blob — both oracles' outputs under their short pack ids, params under theirs. Cover each deny path, the all-clean allow, simultaneous denies (no fail-open), and fail-closed-on-error for **each** oracle.

```bash
opa test my_vault_gate/policy.rego my_vault_gate/policy_test.rego -v
```

> Gotcha: OPA's `object.union` **deep-merges**. To test fail-closed-on-error you must fully *replace* an oracle's slice with `{"error": ...}`, not `object.union` an `error` key onto the clean fields (which leaves the well-formed fields in place and masks the test).

## Step 4 — Deploy: one policy, N PolicyData

No new WASM build. Upload your Rego + schemas, then deploy a single `NewtonPolicy` referencing the reused `policyData` addresses — one `--policy-data-address` flag per oracle:

Addresses below are vaultsfyi + chainalysis on Sepolia / prod (from `deployments.json`). Keep the inline comments OUT of the command — a `\` line-continuation followed by a `#` comment breaks the continuation in bash.

```bash
# --policy-data-address order: vaultsfyi, then chainalysis
newton-cli policy deploy \
  --policy-cids ./my_vault_gate/dist/policy_cids.json \
  --policy-data-address 0x90ef32c7D103D5Af2A546f94BdA994BC37372017 \
  --policy-data-address 0x226d196d565b92952669701Fb6cb85B586706996 \
  --policy-file ./my_vault_gate/policy.rego
# → "Policy deployed successfully at address: 0xYOUR_COMPOSITE..."
```

**On-chain order is position-significant.** The `getPolicyData()` array preserves your `--policy-data-address` flag order, and `PolicyValidationLib.sol` enforces positional equality on every execution. You don't have to mirror that order in your TypeScript, though — `defineComposite` reads `getPolicyData()` and aligns your `modules` array to it automatically (Step 5). What matters is that the **set** of modules you pass matches the deployed oracles.

Requires `newton-cli` with the repeated-`--policy-data-address` form (shipped in newton-prover-avs PR #672). Older CLIs only deploy single-PolicyData policies.

## Step 5 — Wire it up in TypeScript

Install the SDK + the packs you're composing:

```bash
pnpm add @newton-xyz/policy-core@^0.2.0 @newton-xyz/policy-packs viem zod@3
```

```ts
import { defineComposite, encodeCompositePolicyPack } from "@newton-xyz/policy-core";
import { vaultsfyi } from "@newton-xyz/policy-packs/vaultsfyi";
import { chainalysis } from "@newton-xyz/policy-packs/chainalysis";
import { parseAbi } from "viem";

// Builder reads getPolicyData() on-chain and aligns your modules to it. Pass
// them in ANY order — defineComposite reorders to match the deployed array, so
// the emitted manifest is always position-correct. A module whose oracle isn't
// in the on-chain policy throws CompositeModuleSetMismatchError, before setPolicy.
const composite = await defineComposite({
  modules: [vaultsfyi, chainalysis],   // order-independent — aligned to on-chain
  chainId: "11155111",
  env: "prod",
  publicClient,
  policyAddress: "0xYOUR_COMPOSITE...",  // from step 4
});

// Encode the curator's per-module params — keyed by short pack id, validated
// against each module's paramsSchema before bytes are emitted. The Rego in step 2
// enforces only the APY cap, the score floor and the sanctions check; add a rule
// and a probe for every other param you rely on.
const policyParams = encodeCompositePolicyPack(composite, {
  vaultsfyi:   { apy_z_max: 4, risk_score_floor: 80, /* ... */ },
  chainalysis: { deny_on_sanctioned: true, /* ... */ },
});

// The Shield's owner binds the policy, then sets its params.
const shieldAbi = parseAbi([
  "function setPolicyAddress(address policy)",
  "function setPolicy((bytes policyParams, uint32 expireAfter) policyConfig) returns (bytes32)",
]);
const shield = { address: shieldAddress, abi: shieldAbi } as const;
const confirm = async (hash: `0x${string}`) => {
  const { status } = await publicClient.waitForTransactionReceipt({ hash });
  if (status !== "success") throw new Error(`${hash} reverted`);
};
await confirm(await walletClient.writeContract({
  ...shield, functionName: "setPolicyAddress", args: ["0xYOUR_COMPOSITE..."],
}));
await confirm(await walletClient.writeContract({
  ...shield, functionName: "setPolicy", args: [{ policyParams, expireAfter }],
}));
```

### Per call: aggregated prepareQuery

The composite's `prepareQuery` runs every module's `prepareQuery` in parallel and merges the results into one `wasmArgs` blob keyed by short pack id. Pass per-module options keyed by short id — chainalysis needs the depositor address to screen, redstone needs its oracle config, etc.:

```ts
const { wasmArgs } = await composite.prepareQuery(
  { publicClient, target: vault }, // `target` = the manager action's on-chain target (here, the vault)
  {
    chainalysis: { address: depositorAddress },
    // modules with no per-call options omit their key
  },
);
```

If any module's `prepareQuery` rejects, the aggregated call fails fast with a `CompositePrepareQueryError` carrying the offending module — partial `wasmArgs` would let Rego evaluate against missing data, which is worse than failing the intent.

## Step 6 — Verify on-chain

Depositors (and your own integration tests) verify a deployed composite with `introspectComposite`. It walks the read path (`getPolicyAddress` → `getPolicyId` → `getPolicyConfig` → decode the manifest → `getPolicyData()` + `getWasmCid()` per module) and reports whether the manifest matches on-chain state:

```ts
import { introspectComposite, getPolicyManifest } from "@newton-xyz/policy-core";

const report = await introspectComposite({ publicClient, shieldAddress });
report.verification.onChainPolicyDataMatches;  // module addresses match, in order
report.verification.wasmCidsMatch;             // each module's wasmCid matches

// Don't know if a Shield is single-pack or composite? getPolicyManifest dispatches:
const m = await getPolicyManifest({ publicClient, shieldAddress });
m.kind; // "single-pack" | "composite"
```

## Composing a custom oracle alongside published packs

Policy packs are an optional building block, not the only way. A control no published pack covers - a bespoke risk signal, a partner API, a strategy-specific invariant - is a custom oracle you build yourself, and it composes in the same `defineComposite` call as the published packs. One vault policy, any mix of custom and published oracles.

What "custom" costs you that a published pack gives for free: you author and deploy your own `NewtonPolicyData` (the WASM oracle) and its Rego, exactly as the packs do. Steps 1-4 above are the same work, done by you for your oracle. What the SDK gives you is a safe way to describe that oracle to `defineComposite` so it composes without hand-rolling a fragile object.

### Construct the module with `defineOracle`

`defineOracle` builds a valid module object and validates it up front, so a mistake throws at construction with an actionable message instead of failing deep inside the composite build - or worse, fail-closed at attestation time:

```ts
import { defineOracle, defineComposite } from "@newton-xyz/policy-core";
import { z } from "zod";

const myLtvGate = defineOracle({
  // `<short-id>/<purpose>/<version>`. The short id (`bizantine_ltv`) namespaces
  // your oracle's output and params: `data.wasm.bizantine_ltv.*`,
  // `data.params.params.bizantine_ltv.*`. It MUST be a Rego-dot-safe identifier
  // (`^[a-z][a-z0-9_]*$` - snake_case, no hyphens/dots/uppercase: `data.params.params.a-b`
  // parses in Rego as subtraction, not a key) and must NOT collide with a
  // published pack id.
  id: "bizantine_ltv/max-ltv/v1",
  paramsSchema: z.object({ max_ltv_bps: z.number() }),
  wasmArgsSchema: z.object({ position: z.string() }),
  secretsSchema: z.object({}),
  // Your deployed NewtonPolicyData, per (chainId, env). `{}` is valid if you
  // haven't deployed yet - the address is only needed when you compose/encode.
  deployments: {
    "8453": { prod: { policyData: "0xYOUR_POLICY_DATA...", wasmCid: "bafy...", policyCodeHash: "0x...", deployedAt: "2026-07-04" } },
  },
  metadata: { name: "bizantine_ltv", version: "1.0.0", description: "custom LTV gate" },
  // Optional: read chain state per call to build wasmArgs, like a published pack.
});
```

`defineOracle` derives the params JSON Schema from `paramsSchema`. It rejects, at construction: a missing schema; a `paramsSchema` whose derived JSON Schema uses a keyword newton-rego can't parse; an `id` whose short form is not a Rego-dot-safe identifier (`^[a-z][a-z0-9_]*$`); and malformed `deployments` or `metadata`.

> Your oracle's `policy.rego` is NOT vetted the way a published pack's is. Run it through the regorus-builtin discipline before you ship: `opa test` green is necessary but NOT sufficient - `opa.*`, `http`, and `net` compile under `newton-cli`/`opa test` but are absent from the production regorus build (`newton-prover-avs`), so an oracle that uses them ships but fails-closed at attestation. Confirm every builtin your Rego calls is in the production regorus feature set before deploying.

### Compose it with published packs

Pass it in `modules` like any pack. `defineComposite` matches modules to the on-chain `getPolicyData()` array by address: a different number of modules throws `PolicyDataLengthMismatchError`, and an address that isn't in the array throws `CompositeModuleSetMismatchError`. It doesn't check short ids, so make sure yours matches the one your Rego reads:

```ts
const composite = await defineComposite({
  modules: [myLtvGate, vaultsfyi],   // custom + published, order-independent
  chainId: "8453",
  env: "prod",
  publicClient,
  policyAddress: "0xYOUR_COMPOSITE...",  // your NewtonPolicy referencing BOTH policyData addresses
});
```

Everything downstream is identical to the all-published case: `encodeCompositePolicyPack` validates your params against `myLtvGate.paramsSchema`, the aggregated `prepareQuery` runs your module's alongside the packs', and `introspectComposite` verifies your oracle's on-chain address + wasmCid the same way. Your Rego reads `data.wasm.bizantine_ltv.*` / `data.params.params.bizantine_ltv.*` exactly as it reads the published oracles.

## Gotchas

- **Params flat → namespaced.** The single biggest copy mistake. Each pack's standalone Rego uses `t := data.params` (flat); composites use `data.params.params.<short-id>`. Rewrite every params reference when you copy deny rules in.
- **On-chain module order is load-bearing, but the SDK aligns to it for you.** The `--policy-data-address` flag order fixes the on-chain `getPolicyData()` array order, and `PolicyValidationLib.sol` enforces it on every execution. You do NOT have to pass `modules` to `defineComposite` in that same order — it reorders your array to match `getPolicyData()` automatically, so the emitted manifest is always position-correct. Only the **set** must agree; a module whose oracle isn't in the deployed policy throws `CompositeModuleSetMismatchError`.
- **Fail closed by construction.** Don't write `default allow := true` or an `allow` that's just `count(deny) == 0` — an oracle error produces zero denies. Require the well-formedness probes.
- **Short-pack-id uniqueness.** Two modules deriving the same short id (e.g. two versions of the same pack) make `data.params.params.<short-id>` ambiguous. `defineComposite` rejects this.
- **Custom module short id must not shadow a published pack.** A custom `id` like `vaultsfyi/mine/v1` derives short id `vaultsfyi`, which would hijack the published pack's `data.wasm.vaultsfyi` / `data.params.params.vaultsfyi` namespace. `defineOracle` does not reject this, so pick a short id that is not in `KNOWN_PACK_IDS`.
- **Redeploy drift.** If a pack redeploys its `policyData` after you deployed your composite, your composite is still valid on-chain but `module.deployments` no longer matches. Pass `expectedPolicyDataAddresses` + `expectedWasmCids` to `defineComposite` to pin to the historical addresses. See [`define-composite-spec.md`](./define-composite-spec.md) § "historical pin".

## Reference

- [`examples/composite-vaultsfyi-chainalysis/`](../examples/composite-vaultsfyi-chainalysis/) — complete copy-paste example (Rego + tests + deploy recipe + TypeScript)
- [`composite-policies.md`](./composite-policies.md) — architecture + the AVS multi-PolicyData mechanism
- [`composite-manifest-spec.md`](./composite-manifest-spec.md) — the on-chain manifest byte format
- [`define-composite-spec.md`](./define-composite-spec.md) — the `defineComposite` builder API + every typed error
- [`deployments.json`](../deployments.json) — the published `policyData` addresses you compose
