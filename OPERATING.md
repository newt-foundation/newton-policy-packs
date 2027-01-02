# Operating a Newton Policy

This doc covers what comes after you deploy a policy: registering a `PolicyClient`, binding your policy and its params, and uploading encrypted API keys for the packs that need them. The commands need newton-cli 0.7.13 or later; run `newtup` to update.

A pack ships a WASM oracle and a reference `policy.rego`. You deploy your own `NewtonPolicy` from them with the [Quick Start](./README.md#quick-start). To gate an action on several packs, deploy one policy per pack and bind them as a set. See [Policies](https://docs.newton.xyz/developers/vaults/sdk/policies).

## Setup

Set the RPC endpoint and chain:

```bash
export RPC_URL="https://..."
export CHAIN_ID=11155111
```

Store the signing key in an encrypted file. `cast`, from [Foundry](https://getfoundry.sh), creates it, and asks for the key and a password:

```bash
cast wallet import owner --interactive
```

Commands that sign take `--account owner` and ask for the password. This needs newton-cli 0.7.13 or later; run `newtup` to update. Scripts and agents have no terminal for the prompt, so they also pass `--password-file <path>`. An agent must never read or print that file. In CI, set `PRIVATE_KEY` from your secret store instead of passing `--account`.

Every `policy-client` command except `register` and `show` also needs a config file. If you have no `~/.newton/newton-cli.toml`, create it with this content:

```toml
eth_rpc_url = "https://..."
gateway_url = "https://gateway.testnet.newton.xyz"
```

Use `https://gateway.newton.xyz` for mainnet chains. Never store a key in this file. If yours still has a `[signer]` section, remove it.

## Mental model

Three on-chain pieces:

| Piece | What it is | Who deploys it |
|---|---|---|
| **Policy** | Your `NewtonPolicy`: the Rego rules plus the CID of the WASM oracle they read. `newton-cli policy deploy` prints its address. | You, from a pack's reference `policy.rego` |
| **PolicyClient** | Your contract that calls Newton at vault deposit time. It holds the list of policies for that vault. | You, separately (Solidity) |
| **PolicyClientRegistry** | Newton-deployed registry, one per chain. Authority that gates which `PolicyClient` contracts can submit evaluation tasks. | Newton |

The flow at deposit time: vault → your `PolicyClient` → `PolicyClientRegistry` (gates) → prover network → `Policy` (Rego rules) → WASM oracle (your `policy.js`) → external API. The prover decrypts the secrets you uploaded and injects them into the WASM at evaluation time.

The registry address for a chain is in [Newton's contract addresses doc](https://docs.newton.xyz/developers/reference/contract-addresses), or run `newton-cli deployments show --chain-id <CHAIN_ID>`.

## 1. Register your PolicyClient

You need a deployed `PolicyClient` contract first (Solidity, out of scope here; see [Newton's smart contract integration guide](https://docs.newton.xyz/developers/guides/smart-contract-integration)). Log in, then register it. The command opens the Newton dashboard, where your logged-in wallet signs the transaction. That wallet must be the owner of the `PolicyClient`, or the transaction reverts with `NotClientOwner`. The later steps sign as the same owner, with `--account`:

```bash
newton-cli login
newton-cli policy-client register --client 0x<YOUR_POLICY_CLIENT>
```

Verify:

```bash
newton-cli policy-client status --registry 0x<REGISTRY> --client 0x<YOUR_POLICY_CLIENT>
newton-cli policy-client list   --registry 0x<REGISTRY> --owner  0x<YOUR_OWNER_ADDRESS>
```

## 2. Bind your policies and their params

Write a `policies.json` with one entry per policy. This one binds a policy deployed from the balancer pack:

```json
[
  {
    "policy": "0x<YOUR_POLICY_ADDRESS>",
    "params": {
      "max_token_weight_pct": 80,
      "deny_on_underlying_risk": true,
      "min_tvl_usd": 10000000,
      "tvl_drawdown_24h_max_pct": 25,
      "tvl_drawdown_7d_max_pct": 50
    },
    "expire_after": 300
  }
]
```

- `policy` is the address `newton-cli policy deploy` printed. You can also use the `policy` address of an entry in `deployments.json`. If the entry has no `policy` field, its `policyData` address is an oracle contract from before protocol 0.7, so do not use it.
- `params` must match the pack's `<pack>/params_schema.json`.
- `expire_after` is the number of blocks an approval stays valid after the block it was evaluated at. It must be greater than 0. With several policies, the smallest value applies.

If a policy reads API keys, upload them first (see section 4). The new list applies at once, and a policy without its secrets rejects every action.

Then set the list. Only the client's owner can do this:

```bash
newton-cli policy-client set-policies \
  --client 0x<YOUR_POLICY_CLIENT> \
  --policies ./policies.json \
  --account owner
```

The client allows an action only when every policy in the list allows it. The list can hold up to 8 entries.

## 3. Check or change the list

```bash
newton-cli policy-client show --client 0x<YOUR_POLICY_CLIENT>
```

`set-policies` replaces the whole list. To change one param, edit `policies.json` and run it again with every entry you want to keep.

## 4. Upload encrypted secrets (API keys)

Most packs read API keys at evaluation time via `getSecret(name)` inside `policy.js`. Secrets are HPKE-encrypted under a per-prover public key, then uploaded to the gateway and decrypted only inside the prover enclave at evaluation time.

`secrets upload` signs its gateway requests, so use the key of the policy client's owner. No Newton API key is needed.

### a. See which secrets the policy expects

```bash
newton-cli secrets get-schema --policy-address 0x<YOUR_POLICY_ADDRESS>
```

### b. Write a `secrets.json` with the names the pack reads

The key names must match what `policy.js` calls `secret("...")` on. Verify per-pack:

```bash
grep -n 'secret("' <pack>/policy.js
```

### c. Upload

```bash
newton-cli secrets upload \
  --secrets-file   ./secrets.json \
  --policy-client  0x<YOUR_POLICY_CLIENT> \
  --policy-address 0x<YOUR_POLICY_ADDRESS> \
  --account owner
```

The CLI fetches the encryption key and encrypts the file before sending it. Upload once for each policy in the list that reads secrets.

### Per-pack secret keys

Verified by grepping each pack's `policy.js`:

| Pack | Required `secrets.json` keys |
|---|---|
| balancer | _(none — public Balancer GraphQL)_ |
| redstone | _(none — public RedStone cluster)_ |
| blockaid | `BLOCKAID_API_KEY` |
| chainalysis | `CHAINALYSIS_SANCTIONS_KEY`, `CHAINALYSIS_SCREENING_KEY` |
| guardrail | `GUARDRAIL_API_KEY` |
| persona | `PERSONA_API_KEY` |
| sumsub | `SUMSUB_APP_TOKEN`, `SUMSUB_SECRET_KEY` |
| vaultsfyi | `VAULTS_FYI_API_KEY` |
| webacy | `WEBACY_API_KEY` |
| arkham_entity | `ARKHAM_API_KEY` |
| arkham_counterparty | `ARKHAM_API_KEY` |
| arkham_risk | `ARKHAM_API_KEY` |
| pharos_treasury | `PHAROS_API_KEY` |
| pharos_safe_mode | `PHAROS_API_KEY` |
| pharos_redemption | `PHAROS_API_KEY` |
| xerberus_liquidity_exit | `XERBERUS_API_KEY` |
| xerberus_what_if | `XERBERUS_API_KEY` |
| xerberus_common_cause | `XERBERUS_API_KEY` |

Example for sumsub:

```json
{
  "SUMSUB_APP_TOKEN": "sbx:...",
  "SUMSUB_SECRET_KEY": "..."
}
```

## 5. Lifecycle ops

```bash
# The signer must be the owner in the registry record, which transfer-ownership changes
# without changing the owner of the PolicyClient contract. `policy-client status` prints it.

# Pause a registered client (e.g., during an incident)
newton-cli policy-client deactivate --registry 0x<REGISTRY> --client 0x<CLIENT> --account owner

# Resume
newton-cli policy-client activate   --registry 0x<REGISTRY> --client 0x<CLIENT> --account owner

# Hand off ownership of the registry record
newton-cli policy-client transfer-ownership --registry 0x<REGISTRY> --client 0x<CLIENT> --new-owner 0x<NEW_OWNER> --account owner
```

## Troubleshooting

| Symptom | Likely cause | Fix |
|---|---|---|
| `not registered` at task submission | PolicyClient never registered, or was deactivated | `policy-client register` (or `activate`) |
| Tasks succeed but always deny on a policy you just bound | Policy address on the client doesn't match the deployed policy | Run `policy-client show`, then `policy-client set-policies` with the right address |
| Pack returns `no secret: <NAME>` at eval time | The key in `secrets.json` doesn't match what `policy.js` reads | `grep -n 'secret("' <pack>/policy.js` and rename |
| An approval expires before the transaction lands | `expire_after` is too few blocks for the chain's block time | Raise it in `policies.json` and run `set-policies` again |

## For LLM agents helping operators

Before running any of the above on behalf of a user, confirm these inputs (don't synthesize):

1. **Chain** — the target chain id (e.g. mainnet `1`, Base `8453`, Sepolia `11155111`, Base Sepolia `84532`). Must match `CHAIN_ID` and the network behind `RPC_URL`.
2. **PolicyClient address** — the user's deployed `PolicyClient` contract (0x-prefixed). Distinct from the policy address.
3. **Policy address** — the user's own deployed `NewtonPolicy`, from their `newton-cli policy deploy` output, or the `policy` address of an entry in `deployments.json`. Not the `policyData` address of an entry without `policy`, and not an address from `<pack>/deployment.log`.
4. **Registry address** — look up from [Newton contract-addresses docs](https://docs.newton.xyz/developers/reference/contract-addresses) per chain. Never invent.
5. **Signer** — owner of the `PolicyClient`. Verify that the signing key's address (`cast wallet address --account owner`) matches before running `set-policies` or `secrets upload`. For `deactivate`, `activate` and `transfer-ownership`, it must match the owner that `policy-client status` prints, which can differ.
6. **Per-pack secret names** — always re-verify with `grep -n 'secret("' <pack>/policy.js` before writing `secrets.json`. The table in this doc may drift behind code changes.
