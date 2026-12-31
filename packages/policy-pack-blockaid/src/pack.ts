// Hand-written canonical export — survives `pnpm gen:bindings` regen.
// The generated `index.ts` re-exports `pack.ts` when present.
import { defineOracle } from "@newton-xyz/policy-core";
import { deployments } from "./deployments";
import { PACK_AUTHOR, PACK_DESCRIPTION, PACK_LINK, PACK_NAME, PACK_VERSION } from "./metadata";
import { ParamsSchema } from "./params";
import { prepareQuery } from "./prepare-query";
import { SecretsSchema } from "./secrets";
import { WasmArgsSchema } from "./wasm-args";

export { type PrepareQueryOptions, prepareQuery } from "./prepare-query";

/**
 * The Blockaid transaction-scan `PolicyPack`.
 *
 * Pass to `definePolicy(...).with(...)` from `@newton-xyz/vaultkit`. Encoding
 * for the on-chain `policyParams` blob is handled by `encodePolicyParams` /
 * `decodePolicyParams` in `@newton-xyz/policy-core` (UTF-8 JSON,
 * sorted keys) — not per-pack.
 *
 * `prepareQuery` derives the Blockaid `chain` slug from `publicClient.chain.id`
 * and reads `from`/`to`/`value`/`data` from the SDK's per-call options bag —
 * these mirror the on-chain transaction the depositor is about to submit, so
 * they can't be inferred from `PrepareQueryArgs` alone.
 */
export const blockaid = defineOracle({
	id: `${PACK_NAME}/transaction-scan/v1`,
	paramsSchema: ParamsSchema,
	wasmArgsSchema: WasmArgsSchema,
	secretsSchema: SecretsSchema,
	prepareQuery,
	deployments,
	metadata: {
		name: PACK_NAME,
		version: PACK_VERSION,
		description: PACK_DESCRIPTION,
		author: PACK_AUTHOR || undefined,
		link: PACK_LINK || undefined,
	},
});
