# `@newton-xyz/policy-pack-chainalysis`

Gates vault deposits using Chainalysis Sanctions Screening (free, OFAC) and Address Screening v2 (paid risk categorization)

Typed TypeScript bindings for the Newton **chainalysis** policy pack. Generated from the AVS-side artifacts at [`/chainalysis/`](../../chainalysis/) in this repo.

## Install

```bash
pnpm add @newton-xyz/policy-packs
```

Import from `@newton-xyz/policy-packs/chainalysis`.

## What's exported

| Export | Source | Purpose |
|---|---|---|
| `chainalysis` (the pack's `PolicyPack` type) | `pack.ts` | Canonical pack object; pass to `definePolicy(...).with(...)` from `@newton-xyz/vaultkit`. |
| `prepareQuery`, `PrepareQueryOptions` | `prepare-query.ts` | Reads the screened wallet `address` from the SDK options bag. |
| `WasmArgsSchema` (zod) + `WasmArgs` (type) | `wasm_args_schema.json` | Inputs the pack's WASM receives at evaluation time. |
| `SecretsSchema` (zod) + `Secrets` (type) | `secrets_schema.json` | API credentials uploaded before run/sim. |
| `ParamsSchema` (zod) + `Params` (type) | `params_schema.json` | Configuration thresholds, set at policy upload time. |
| `deployments` | top-level `deployments.json` | `chainId → env → { policyData, wasmCid, policyCodeHash, deployedAt }` |
| `PACK_NAME`, `PACK_VERSION`, `PACK_DESCRIPTION`, `PACK_LINK`, `PACK_AUTHOR` | `policy_metadata.json` | Static pack identity. |

## Regeneration

The generated `src/*` files (everything except `pack.ts` and `prepare-query.ts`) are emitted from the upstream JSON schemas. Edit the schemas under [`/chainalysis/`](../../chainalysis/) and run `pnpm gen:bindings` from the repo root to regenerate.

The hand-written files, `package.json`, `tsconfig.json`, `tsup.config.ts`, and this README survive regen — you can hand-tune them.

