# Newton Policy Packs

Example policies for the Newton Protocol. Each policy is a top-level directory that can be built, simulated, and deployed using `newton-cli`.

This repo also publishes TypeScript bindings for every pack from [`packages/`](./packages/) as [`@newton-xyz/policy-packs`](https://www.npmjs.com/package/@newton-xyz/policy-packs), for use with [`@newton-xyz/vaultkit`](https://www.npmjs.com/package/@newton-xyz/vaultkit). Import each pack from its own subpath, e.g. `@newton-xyz/policy-packs/vaultsfyi`. See [`packages/README.md`](./packages/README.md) for layout and regen workflow.

## Prerequisites

```bash
# Install newton-cli
curl -L cli.newton.xyz | sh && newtup

# Check all deps are installed
newton-cli doctor

# The deploy steps need newton-cli 0.7.13 or later. Run `newtup` to update.
newton-cli --version
```

If `doctor` reports missing packages:

```bash
npm install -g @bytecodealliance/jco @bytecodealliance/componentize-js @bytecodealliance/preview2-shim
```

## Quick Start

```bash
# 1. Clone and setup
git clone <repo-url> && cd newton-policy-packs

# 2. Set the RPC endpoint and chain
export RPC_URL="https://ethereum-sepolia-rpc.publicnode.com"
export CHAIN_ID=11155111
```

Store the signing key in an encrypted file. `cast`, from [Foundry](https://getfoundry.sh), creates it, and asks for the key and a password:

```bash
cast wallet import owner --interactive
```

Commands that sign take `--account owner` and ask for the password. This needs newton-cli 0.7.13 or later; run `newtup` to update. In CI, set `PRIVATE_KEY` from your secret store instead of passing `--account`. The upload commands refuse `--account` while `NEWTON_SESSION` is set, in the shell or in a `.env` file.

```bash
# 3. Build the WASM. dist/policy.wasm is not in git. Pass the --disable flags
#    or the WASM will import wasi:http/types, which the runtime rejects.
#    Removing the old file first means a failed build cannot upload it.
rm -f ./vaultsfyi/dist/policy.wasm
jco componentize ./vaultsfyi/policy.js \
  --wit ./vaultsfyi/newton-provider.wit \
  -n newton-provider \
  --disable http --disable random --disable fetch-event --disable stdio \
  -o ./vaultsfyi/dist/policy.wasm

# 4. Simulate locally. configs/ is not in git: first write wasm_args.json,
#    intent.json and params.json (see "Config Convention" below).
newton-cli policy simulate \
  --wasm-args ./vaultsfyi/configs/wasm_args.json \
  --intent-json ./vaultsfyi/configs/intent.json \
  --policy-params-data ./vaultsfyi/configs/params.json \
  --rego-file ./vaultsfyi/policy.rego \
  --entrypoint vault_risk_rating.allow \
  --wasm-file ./vaultsfyi/dist/policy.wasm

# 5. Copy the policy files into dist/, upload them to the gateway and write
#    their CIDs to a manifest. Removing the old manifest first means step 6
#    cannot deploy old CIDs if the upload fails.
mkdir -p ./vaultsfyi/dist && rm -f ./vaultsfyi/dist/policy_cids.json
cp ./vaultsfyi/{policy.rego,params_schema.json,policy_metadata.json} ./vaultsfyi/dist/
newton-cli policy-files upload-cids \
  -d ./vaultsfyi/dist \
  --entrypoint vault_risk_rating.allow \
  --secrets-schema-file ./vaultsfyi/secrets_schema.json \
  -o ./vaultsfyi/dist/policy_cids.json \
  --account owner

# 6. Deploy the policy. It prints the address to bind to your client.
#    The jq check stops a policy with no WASM oracle, which would deny everything.
jq -e '.wasmCid // "" | length > 0' ./vaultsfyi/dist/policy_cids.json && \
newton-cli policy deploy \
  --policy-cids ./vaultsfyi/dist/policy_cids.json \
  --policy-file ./vaultsfyi/policy.rego \
  --account owner
```

One `NewtonPolicy` contract holds both the Rego rules and the CID of the WASM oracle. There is no separate PolicyData contract to deploy.

To use a pack's published WASM instead of your own build, skip steps 3 and 4, leave `dist/policy.wasm` out of `dist/`, and set the manifest's `wasmCid` between steps 5 and 6:

```bash
WASM_CID=$(jq -r '.packs.vaultsfyi["11155111"].prod.wasmCid' deployments.json)
jq --arg cid "$WASM_CID" '.wasmCid = $cid' ./vaultsfyi/dist/policy_cids.json > cids.tmp \
  && mv cids.tmp ./vaultsfyi/dist/policy_cids.json
```

Each gateway environment has its own file store, and the WASM must already be in the one you deploy for. If you are not sure it is, build and upload it yourself.

### Common pitfalls

- **`component imports instance wasi:http/types@0.2.10`** at simulate or evaluation time: the WASM was built without `--disable http --disable random --disable fetch-event --disable stdio`. Rebuild, upload and deploy again, then bind the new policy address.
- **`private_key is required` / `rpc_url is required`**: pass `--account owner`, and export `RPC_URL` and `CHAIN_ID`. The CLI does not read a key from `~/.newton/newton-cli.toml`; never store one there.
- **`No wasmCid in policy_cids.json`**: `dist/policy.wasm` was missing when you ran `upload-cids`. The CLI warns and deploys a policy with no oracle, so build the WASM or set `wasmCid`, then deploy again.
- **`unrecognized subcommand 'generate-cids'` or `'policy-data'`**: those commands were removed by newton-cli 0.7.7. Use the steps above.
- **`unrecognized subcommand 'upload-cids'`**: your CLI is older than 0.7.7. Run `newtup` to update it.

These steps only deploy the policy. To use it in a vault you also register a PolicyClient, bind the policy with its params, and, for packs that read API keys, upload encrypted secrets. See [OPERATING.md](./OPERATING.md).

## Deployed addresses

[`deployments.json`](./deployments.json) lists the published `wasmCid` of each pack by chain and environment. Packs that are not in the file have no published WASM, so build it yourself. Take the `wasmCid` from there when you deploy a policy that reuses a pack's oracle.

An entry with a `policy` field is a deployed `NewtonPolicy` that you can bind directly, or you can deploy your own copy. An entry without one is from before protocol 0.7: its `policyData` address is an oracle contract, not a policy, so do not pass it to `policy-client set-policies`. Deploy your own policy and bind that address. To gate one action on several packs, deploy one policy per pack and bind them together as a set. See [Policies](https://docs.newton.xyz/developers/vaults/sdk/policies).

## Creating a New Policy

Copy an existing pack and rename the Rego package:

```bash
cp -r vaultsfyi my_policy
# edit my_policy/policy.js, policy.rego (rename `package vault_risk_rating` → `package my_policy`),
# params_schema.json, policy_metadata.json, policy_data_metadata.json, README.md,
# secrets_schema.json (or delete it and drop --secrets-schema-file from the upload command),
# then run the build and deploy steps from Quick Start.
```

## Environment Setup

Export these before deploying. The deploy commands do not read them from `~/.newton/newton-cli.toml`:

| Variable | Description |
|----------|-------------|
| `CHAIN_ID` | Target chain (`11155111` for Sepolia, `1` for mainnet) — **required** |
| `RPC_URL` | Ethereum RPC endpoint — **required** for any deploy step |
| `PRIVATE_KEY` | Deployer wallet private key (0x-prefixed), for CI. On your own machine, use `--account` instead |

## Project Structure

```
newton-policy-packs/
├── vaultsfyi/             # Vault risk-rating gate (vaults.fyi)
├── redstone/              # Oracle-divergence gate
├── webacy/                # Pegged-token depeg-risk gate
├── chainalysis/           # Sanctions / address-screening gate
├── blockaid/              # Transaction-time exploit gate
├── guardrail/             # On-chain monitoring gate
├── persona/               # KYC / identity gate
├── sumsub/                # KYC / applicant gate (HMAC-signed)
├── balancer/              # Composite Balancer pool-risk gate
├── arkham_entity/         # Entity-aware spending-tier gate (Arkham)
├── arkham_counterparty/   # Adaptive counterparty-baseline gate (Arkham)
├── arkham_risk/           # Explainable risk-exposure gate (Arkham)
├── pharos_treasury/       # Risk-adjusted stablecoin treasury gate (Pharos)
├── pharos_safe_mode/      # Graduated stablecoin safe-mode gate (Pharos)
├── pharos_redemption/     # Redemption-backed asset gate (Pharos)
├── xerberus_liquidity_exit/ # Position exit-time gate (Xerberus)
├── xerberus_what_if/      # Portfolio concentration and liquidity-delta gate (Xerberus)
├── xerberus_common_cause/ # Shared failure-mechanism gate (Xerberus)
└── package.json           # jco build deps
```

Each pack has the same shape:

```
<pack>/
├── policy.js                 # WASM oracle source
├── policy.rego               # Rego rules (reference impl — copy & adapt; not a blessed policy)
├── policy_test.rego          # Rego unit tests
├── newton-provider.wit
├── params_schema.json
├── wasm_args_schema.json
├── policy_metadata.json
├── policy_data_metadata.json
├── configs/                  # Simulation configs (gitignored)
│   ├── wasm_args.json
│   ├── params.json
│   └── intent.json
├── dist/                     # Build output
└── README.md
```

## Rego unit tests

Each pack ships a `policy_test.rego` file. Run it directly with `opa`:

```bash
opa test ./vaultsfyi/policy.rego ./vaultsfyi/policy_test.rego -v
```

## Config Convention

Each policy has a `configs/` subdirectory (gitignored) with:
- `wasm_args.json` — Input to the WASM oracle (may contain API keys for local testing)
- `params.json` — Policy parameters evaluated by Rego
- `intent.json` — Transaction intent being evaluated

Pass these to `newton-cli policy simulate` via `--wasm-args`, `--policy-params-data`, and `--intent-json` (with `--rego-file`, `--entrypoint` and `--wasm-file`, plus `--secrets-file` for packs that read API keys — see the [Quick Start](#quick-start) for the full invocation).

## Included Policies

Each pack is a single-gate primitive. They compose: bind several policies to one PolicyClient, and it allows an action only when every policy allows it.

### vaultsfyi

Vault risk-rating gate using [vaults.fyi](https://vaults.fyi) — APY anomalies, TVL drawdowns, risk-score floor, allocation-change detection. See [vaultsfyi/README.md](./vaultsfyi/README.md).

### redstone

Oracle-divergence gate. Compares [RedStone](https://redstone.finance) median price to the on-chain oracle a vault uses; denies when divergence exceeds a hard cap or the RedStone feed is stale. Optional sustained-drift branch. See [redstone/README.md](./redstone/README.md).

### webacy

Pegged-token depeg-risk gate using [Webacy](https://webacy.com)'s depeg-monitor API — denies on token collapse, recent depeg events in a lookback window, sustained days-below-peg streaks, or stale upstream data. See [webacy/README.md](./webacy/README.md).

### chainalysis

Sanctions / address-screening gate using [Chainalysis](https://www.chainalysis.com) Sanctions Screening (free, OFAC) and Address Screening v2 (paid, full categorization). See [chainalysis/README.md](./chainalysis/README.md).

### blockaid

Transaction-time exploit gate using [Blockaid](https://www.blockaid.io) — classifies the proposed deposit as Malicious/Warning/Benign, simulates the state-diff, denies on missing share receipt or value skim. See [blockaid/README.md](./blockaid/README.md).

### guardrail

On-chain monitoring gate using [Guardrail](https://guardrail.so) — denies on active high/critical alerts or when the protocol's health score falls below floor. See [guardrail/README.md](./guardrail/README.md).

### persona

KYC/identity gate using [Persona](https://withpersona.com). Looks up the depositor's Inquiry by `reference-id = wallet_address`, denies on unapproved status, expired KYC, country/age failures, or watchlist hits. See [persona/README.md](./persona/README.md).

### sumsub

KYC/applicant gate using [SumSub](https://sumsub.com). Same shape as the Persona gate but built around SumSub's HMAC-signed Applicant API. See [sumsub/README.md](./sumsub/README.md).

### balancer

Composite Balancer pool-risk gate (public API, no key). Token-weight drift, non-allowlisted tokens in pool, optional underlying-yield-source check, TVL floor + 24h/7d drawdowns. See [balancer/README.md](./balancer/README.md).

### arkham_entity

Entity-aware spending-tier gate using [Arkham Intelligence](https://arkm.com). Tiers the limit by who the destination is: a verified, approved-category entity gets the full tier, an unlabelled address gets an introductory cap, low-confidence attribution denies, and a prohibited tag denies outright. See [arkham_entity/README.md](./arkham_entity/README.md).

### arkham_counterparty

Adaptive counterparty gate using [Arkham Intelligence](https://arkm.com). Judges a payment against the sender's own history — established relationships clear, while new recipients, anomalous amounts, concentration spikes, and outflow above the wallet's normal baseline deny. See [arkham_counterparty/README.md](./arkham_counterparty/README.md).

### arkham_risk

Explainable risk-exposure gate using [Arkham Intelligence](https://arkm.com). Denies direct or near-hop exposure to curator-configured severe categories, escalates distant exposure only when materially large or recent, tolerates configured dust, and names the offending transaction path. See [arkham_risk/README.md](./arkham_risk/README.md).

### pharos_treasury

Risk-adjusted stablecoin treasury gate using [Pharos](https://pharos.watch). Admits an asset only when there is no active depeg, stress is below threshold, the redemption route is approved, and exit capacity comfortably exceeds the resulting position. See [pharos_treasury/README.md](./pharos_treasury/README.md).

### pharos_safe_mode

Graduated stablecoin safe-mode gate using [Pharos](https://pharos.watch). Under elevated stress or an active depeg it blocks exposure-increasing actions while leaving withdrawals, redemptions and swaps into approved safer assets open. The only pack that reads the attested intent (`input.function.name`). See [pharos_safe_mode/README.md](./pharos_safe_mode/README.md).

### pharos_redemption

Redemption-backed asset gate using [Pharos](https://pharos.watch). Admits a stablecoin only when direct redemption is available through an approved provider and mechanism, limits support the position size, and the response is current. See [pharos_redemption/README.md](./pharos_redemption/README.md).

### xerberus_liquidity_exit

Liquidity exit gate using [Xerberus](https://xerberus.io). Denies acquiring a position that cannot be unwound within a curator-set number of days at a bounded market impact, or when the Xerberus data window is stale. See [xerberus_liquidity_exit/README.md](./xerberus_liquidity_exit/README.md).

### xerberus_what_if

Portfolio what-if gate using [Xerberus](https://xerberus.io). Simulates the book before and after a change and denies one that concentrates it, raises token HHI, erodes the share exitable within 30 days, or lengthens the slowest exit. Pure removals can be exempted from the staleness checks so an agent can always de-risk. See [xerberus_what_if/README.md](./xerberus_what_if/README.md).

### xerberus_common_cause

Common-cause gate using [Xerberus](https://xerberus.io). Denies when apparently diversified venues share one upstream node (a token, protocol, oracle or governance contract) with too much of the book behind it, a high expected loss share, or a node id the curator forbids. See [xerberus_common_cause/README.md](./xerberus_common_cause/README.md).

## Contributing a new pack

Partners and external developers integrating a new data service should follow the step-by-step guide in [`docs/CONTRIBUTING.md`](./docs/CONTRIBUTING.md). It covers naming conventions, the file inventory a pack ships, OPA tests, the four-cell deploy flow, and the npm publish path.

## Reference

- [Newton Developer Docs](https://docs.newton.xyz/developers/overview/core-concepts)
- [Policy Lifecycle Guide](https://github.com/newt-foundation/newton-prover-avs/blob/unified/main/bin/newton-cli/docs/policy-lifecycle.md)
- [`docs/CONTRIBUTING.md`](./docs/CONTRIBUTING.md) — adding a new policy pack
- [`docs/writing-composite-policies.md`](./docs/writing-composite-policies.md) — combining multiple oracles into one composite policy (before protocol 0.7)
- [`examples/composite-vaultsfyi-chainalysis/`](./examples/composite-vaultsfyi-chainalysis/) — complete composite example (before protocol 0.7)
- [`docs/composite-policies.md`](./docs/composite-policies.md) — composite architecture (before protocol 0.7)
- [`OPERATING.md`](./OPERATING.md) — post-deploy lifecycle (PolicyClient + secrets)
