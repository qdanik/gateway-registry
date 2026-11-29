# Publishing gateway-registry on gonka mainnet

This guide takes the contract from source to a live registry that gateways write to, deployed from one personal key. The steps are build and checksum, store, instantiate, sync the writers, wire the gateways, verify, then upgrade, pause and roll back. The last section hands the admin to a multisig or to governance when you want that.

Every command below is meant to be pasted into one bash session, in order, with the placeholders in angle brackets replaced; in the last section the multisig and governance routes are alternatives, so run each on its own contract. Chain facts were read from mainnet at block height 7291292 (2026-11-29) with read-only queries; read them again before you start, because governance can change them.

## What mainnet requires

```bash
export CHAIN_ID=gonka-mainnet
export NODE=http://node1.gonka.ai:8000/chain-rpc/
export KEYRING_BACKEND=<KEYRING_BACKEND>
q() { local out; out=$(inferenced query "$@" --node "$NODE" -o json) || return 1; grep -v '^WARNING' <<<"$out"; }
curl -s "${NODE}status" | jq -r '.result.node_info.network'
curl -s "${NODE}abci_info" | jq -r '.result.response.version'
q wasm params
q gov params | jq '.params | {min_deposit, expedited_min_deposit, max_deposit_period, voting_period, expedited_voting_period, quorum, threshold, expedited_threshold, veto_threshold}'
q inference params | jq '.params.fee_params | {enabled_fee_groups, groups: [.groups[] | {name, min_gas_price}]}'
q inference params | jq '.params.devshard_escrow_params.allowed_creator_addresses | length'
```

The RPC URL must end with a slash, otherwise the node answers a POST with a redirect and every query fails with `invalid character '<'`. `node2.gonka.ai` serves the same path if `node1` is down.

What those queries returned:

- The chain id is `gonka-mainnet` and the application version is `v0.2.16-post3`. The chain runs wasmd `v0.54.2-gonka.1` with wasmvm `v2.2.4` and the capabilities `iterator`, `staking`, `stargate` and `cosmwasm_1_1` to `cosmwasm_2_0` (`inference-chain/go.mod` and `AllCapabilities` in `inference-chain/app/legacy.go` of https://github.com/gonka-ai/gonka at tag `release/v0.2.16-post3`).
- `code_upload_access` is `Everybody` and `instantiate_default_permission` is `Everybody`. Store and instantiate are ordinary transactions from any funded account, and no governance proposal is needed to publish this contract.
- The 122 code ids on mainnet were all uploaded directly by their creators, none by the governance module, and none of the 121 proposals so far carries a `MsgStoreCode`. Governance was used to instantiate (4 proposals), to execute (83) and once to migrate a contract: proposal 95, whose `MsgMigrateContract` is sent by the governance module account, so that account is the wasm admin of that contract.
- Because anyone can store and instantiate, anyone can also publish a copy of this code. Publish the code id and contract address you deploy, and give gateways only that address.
- Fee groups: `enabled_fee_groups` is `epoch` and `cosmos`, both at a minimum gas price of 1 ngonka, and there is no `wasm` group. Wasm messages therefore carry no chain-level minimum price today, and neither do governance messages. A node can still set its own `minimum-gas-prices`, so every command here pays 1 ngonka per unit of gas, the price the gateway pays. The fee is charged in full whatever gas the transaction uses. A fee above 100 GNK (100000000000 ngonka) is refused.
- If governance enables the `wasm` group, `inference-chain/app/ante_fee.go` requires the fee in `ngonka` to be at least the gas limit times that group's `min_gas_price`, and the gateway's registry write then needs a matching `GATEWAY_REGISTRY_TX_FEE_AMOUNT`.
- Governance parameters: minimum deposit 500000000000 ngonka (500 GNK), expedited deposit 1000000000000 ngonka, voting period 48 h, expedited voting period 12 h, quorum 0.25, threshold 0.5, veto threshold 0.334, expedited threshold 0.667. One GNK is 1000000000 ngonka.
- `devshard_escrow_params.allowed_creator_addresses` lists 18 addresses. A gateway writes to the registry only while its address is in that list and in the contract's writers, so the writers must follow this list (see "Sync the writers").
- The block size limit is 22020096 bytes with no block gas limit, so the 378 KB contract fits in one transaction.

## Prerequisites

Build `inferenced` from the tag the network runs, which is the version printed by the `abci_info` query above:

```bash
git clone https://github.com/gonka-ai/gonka && cd gonka && git checkout release/v0.2.16-post3
(cd inference-chain && make build)
export PATH="$PWD/inference-chain/build:$PATH"
```

You need `jq`, `curl`, `git`, a Rust toolchain through `rustup` (or Docker) and one funded key in the keyring. That one key is the deployer, the contract's `owner` and the wasm admin. If you have no key yet, create it with `inferenced keys add <KEY> --keyring-backend <KEYRING_BACKEND>`, back up its mnemonic offline and send it funds. Every transaction pays a fee of 1 ngonka per unit of gas limit, charged in full, so the key needs this much for the steps up to "Pause and roll back":

- Store: 4000000 ngonka.
- Instantiate: 400000.
- `SyncWriters`: 600000, and again for every later sync.
- `UpdateConfig`: 300000 for each call.
- `SetPaused`: 300000 for each call, so 600000 to pause and resume.
- Upgrade: 4000000 to store the new code and 400000 to migrate.

Deploying, syncing the writers, one `UpdateConfig`, one pause with its resume and one upgrade add up to 10300000 ngonka (about 0.01 GNK); fund the key with 11000000 ngonka to leave some room. The gateway's own key pays its registry writes separately.

```bash
export KEY=<KEY>
export ADDR=$(inferenced keys show "$KEY" -a --keyring-backend "$KEYRING_BACKEND")
q bank balances "$ADDR" | jq -c '.balances'
```

The balance must show at least that much `ngonka`. These two helpers send a transaction from a key and wait for it:

```bash
send() {
  local gas="$1" from="$2" out; shift 2
  out=$(inferenced tx "$@" --from "$from" --gas "$gas" --fees "${gas}ngonka" --node "$NODE" --chain-id "$CHAIN_ID" --keyring-backend "$KEYRING_BACKEND" --broadcast-mode sync --yes -o json | grep -v '^WARNING')
  [ "$(jq -r .code <<<"$out" 2>/dev/null)" = 0 ] || { echo "$out"; return 1; }
  wait_tx "$(jq -r .txhash <<<"$out")"
}
wait_tx() {
  local tx
  for _ in $(seq 1 30); do tx=$(q tx "$1" 2>/dev/null) && break; sleep 2; done
  echo "$tx" > last-tx.json
  jq '{code, gas_wanted, gas_used, raw_log}' last-tx.json
  jq -e '.code == 0' last-tx.json > /dev/null
}
```

`send <gas> <key> <tx arguments>` signs with the key and pays `gas` ngonka. It prints `code` (0 is success), the gas wanted and the gas used, and leaves the full transaction in `last-tx.json`. A transaction that fails in the block, such as an unauthorised call, still pays its fee.

## Build and checksum

The optimizer image `cosmwasm/optimizer:0.16.1` named in the `Makefile` pins Rust 1.81.0 (`FROM rust:1.81.0-alpine`) and runs `wasm-opt` from binaryen `version_116` with `-Os --signext-lowering`. Stay on 1.81.0. A plain `cargo build` with Rust 1.82 or later is refused by the chain's wasmvm at store with `reference-types not enabled`; only the `wasm-opt` pass makes such a build acceptable, and a different toolchain gives a different checksum from everyone else's.

```bash
git clone https://github.com/qdanik/gateway-registry && cd gateway-registry
git checkout <RELEASE_COMMIT>
make build
cat artifacts/checksums.txt
```

Without Docker, the same steps are:

```bash
rustup toolchain install 1.81.0 --profile minimal -t wasm32-unknown-unknown
RUSTFLAGS='-C link-arg=-s' cargo +1.81.0 build --release --lib --target wasm32-unknown-unknown --locked
mkdir -p artifacts
wasm-opt -Os --signext-lowering target/wasm32-unknown-unknown/release/gateway_registry.wasm -o artifacts/gateway_registry.wasm
shasum -a 256 artifacts/gateway_registry.wasm
```

`wasm-opt` must be binaryen `version_116`; check it with `wasm-opt --version`. The checksum depends on the build environment, because compiled-in source paths differ between machines. Build once, record the checksum in your release notes, and let everyone else verify the code on chain (next section) instead of rebuilding.

## Store

```bash
export WASM=artifacts/gateway_registry.wasm
send 4000000 "$KEY" wasm store "$WASM"
export CODE_ID=$(jq -r '.events[] | select(.type=="store_code") | .attributes[] | select(.key=="code_id") | .value' last-tx.json | head -n 1)
echo "$CODE_ID"
```

The store used 2822214 gas when measured; the limit of 4000000 leaves room. The default gas limit of `inferenced tx` is 200000 and fails with `out of gas`. Check that the code on chain is the file you built. The chain reports the checksum in upper case, so compare in lower case:

```bash
q wasm code-info "$CODE_ID" | jq -r '.checksum' | tr 'A-F' 'a-f'
shasum -a 256 "$WASM" | cut -d' ' -f1
inferenced query wasm code "$CODE_ID" downloaded.wasm --node "$NODE"
shasum -a 256 downloaded.wasm | cut -d' ' -f1
```

All three hashes must be equal.

## Choose the admin

The wasm admin is the only account that can migrate the contract, and a contract instantiated without one can never change its code, so never pass `--no-admin`. The default is the same personal key as admin, which is what the commands below do; the contract's `owner` is a separate role, `SetOwner` does not move the admin, and here the same key holds both. One key then controls both the registry's data and its code, so keep it offline-backed. The admin can be handed over later with `set-contract-admin` to a multisig or to the governance module account without redeploying; see "Handing the admin to a multisig or to governance".

## Instantiate

```bash
export INIT=$(jq -nc --arg owner "$ADDR" '{owner: $owner, writers: [], max_endpoint_len: 256, max_topics: 16, max_instances_per_address: 16, min_update_interval_blocks: 100}')
send 400000 "$KEY" wasm instantiate "$CODE_ID" "$INIT" --label gateway-registry --admin "$ADDR"
export CONTRACT=$(jq -r '.events[] | select(.type=="instantiate") | .attributes[] | select(.key=="_contract_address") | .value' last-tx.json | head -n 1)
echo "$CONTRACT"
```

The instantiate used 191284 gas. The values match what the gateway assumes:

- `max_instances_per_address` 16 and `max_endpoint_len` 256 are the gateway's own limits.
- `min_update_interval_blocks` 100 is what the gateway assumes when it decides to rewrite an entry; a higher value makes writes fail until the interval has passed.
- `instance_ttl_blocks` 16200 and `prune_per_write` 10 are not part of the instantiate message. They are fixed at instantiate, and `UpdateConfig` is the only way to change them. The gateway refreshes its entry every 4050 blocks, a quarter of the TTL, so an entry stays visible for 16200 blocks, which is four refresh intervals. A gateway can miss two refreshes in a row and keep its entry; a third missed refresh lets it expire.
- The gateway's registry write is sized at 300000 gas for exactly `max_instances_per_address` 16 and `prune_per_write` 10. If you raise either with `UpdateConfig`, raise `GATEWAY_REGISTRY_TX_GAS_LIMIT` and `GATEWAY_REGISTRY_TX_FEE_AMOUNT` first, or writes run out of gas and pay the whole fee.
- No message takes funds, and the contract refuses attached coins.

`writers` stays empty here; the next step fills it from the chain's allowlist. Check what was created, in particular that the admin is set:

```bash
q wasm contract "$CONTRACT" | jq -c '.contract_info | {code_id, creator, admin, label}'
q wasm contract-state smart "$CONTRACT" '{"config":{}}' | jq -c '.data'
```

The owner (your key) changes every limit with `UpdateConfig`, which takes all six values. This call sets the values above again, uses about 144000 gas, and shows the shape of the message:

```bash
send 300000 "$KEY" wasm execute "$CONTRACT" '{"update_config":{"max_endpoint_len":256,"max_topics":16,"max_instances_per_address":16,"min_update_interval_blocks":100,"instance_ttl_blocks":16200,"prune_per_write":10}}'
```

Record the code id and the contract address in your release notes. They identify your deployment among any copies others publish.

## Sync the writers

The contract keeps its own list of writers. It is separate from the chain's `allowed_creator_addresses`, and only the owner changes it with `SyncWriters`. Set it to the current allowlist:

```bash
export WRITERS=$(q inference params | jq -c '.params.devshard_escrow_params.allowed_creator_addresses')
send 600000 "$KEY" wasm execute "$CONTRACT" "$(jq -nc --argjson w "$WRITERS" '{sync_writers: {writers: $w}}')"
diff <(jq -r '.[]' <<<"$WRITERS" | sort) <(q wasm contract-state smart "$CONTRACT" '{"writers":{"limit":100}}' | jq -r '.data[]' | sort) && echo writers match the allowlist
```

A sync of one address used 140756 gas and a sync of 19 used 234957; each address adds about 5000, so the limit of 600000 covers the allowlist with room to grow. The contract owner runs it, and must run it again every time the allowlist changes. `SyncWriters` replaces the whole list and deletes every instance of an address that leaves it. The contract's queries keep working while the lists differ, but a gateway that is on the allowlist and missing from the writers has its writes refused, and one that is in the writers and not on the allowlist does not write at all.

## Wire the gateways

Each gateway that is on the allowlist needs the contract address, a unique instance id and an advertised URL, plus the key of its allowlisted address. The variables are described in `devshard/cmd/gateway/docs/peerload.md` and `devshard/cmd/gateway/docs/configuration.md` in the gonka repository, branch `gateway/peerload-v7` of https://github.com/qdanik/gonka.

```bash
export GATEWAY_KEY=<GATEWAY_KEY>
export GATEWAY_PEER_KEY=$(echo y | inferenced keys export "$GATEWAY_KEY" --unarmored-hex --unsafe --keyring-backend "$KEYRING_BACKEND" 2>/dev/null | grep -E '^[0-9a-f]{64}$')
export GATEWAY_PEER_ENABLED=true
export GATEWAY_PEER_REGISTRY_CONTRACT="$CONTRACT"
export GATEWAY_PEER_INSTANCE_ID=<INSTANCE_ID>
export GATEWAY_PEER_ADVERTISE_URL=<ADVERTISE_URL>
export GATEWAY_PEER_LISTEN=:8443
export GATEWAY_PEER_IDENTITY_KEY_ENV=GATEWAY_PEER_KEY
export GATEWAY_REGISTRY_TX_GAS_LIMIT=300000
export GATEWAY_REGISTRY_TX_FEE_AMOUNT=300000
export DEVSHARD_TX_FEE_DENOM=ngonka
```

Rules the gateway enforces:

- The channel is off unless `GATEWAY_PEER_ENABLED` is true and `GATEWAY_PEER_REGISTRY_CONTRACT` is set. With it on, `GATEWAY_PEER_INSTANCE_ID`, `GATEWAY_PEER_ADVERTISE_URL` and `GATEWAY_PEER_IDENTITY_KEY_ENV` are required, and a missing one refuses the boot.
- `GATEWAY_PEER_IDENTITY_KEY_ENV` holds the name of the variable that carries the private key, not the key. Keep that variable in the process environment or a secret store, never in a file under version control.
- The instance id is 1 to 32 characters of lowercase letters, digits and `-`. The advertised URL is `https://host:port` of at most 256 bytes. Replicas of one address need an id and a URL each.
- The gateway writes with `RegisterInstance` only while its address is in `devshard_escrow_params.allowed_creator_addresses` and in the contract's writers. A refusal still pays the fee, and the gateway backs off from 300 s up to 6 h.
- The write has a gas limit of 300000 and a fee of 300000 ngonka, which is a gas price of 1. It costs at most that fee every 4050 blocks, about 6 h, per instance. The measured gas of a gateway's first write was between 145432 and 158589. When the chain enables the `wasm` fee group, raise the fee to at least the limit times that group's price.

## Verify

Once a gateway has started and read the registry, its entry shows up. Run these after the gateway is up:

```bash
export GATEWAY_ADDR=$(inferenced keys show "$GATEWAY_KEY" -a --keyring-backend "$KEYRING_BACKEND")
q wasm contract-state smart "$CONTRACT" "$(jq -nc --arg a "$GATEWAY_ADDR" '{members_of: {addresses: [$a]}}')" | jq -c '.data'
q wasm contract-state smart "$CONTRACT" '{"members":{"limit":100}}' | jq -c '.data | {count: (.members | length), next_start_after}'
q txs --query "message.sender='$GATEWAY_ADDR'" --limit 5 | jq -c '.txs[] | {height, code, gas_wanted, gas_used}'
```

`MembersOf` lists the unexpired instances of each address, and `Members` pages through all of them. A page reads at most 300 stored instances, so continue from `next_start_after` until it is `null`.

## Upgrade by migrate

Build the new version, bump `version` in `Cargo.toml` and `Cargo.lock`, and store it. `migrate` refuses to go to an older version than the stored one, and the same version is accepted. Read the version recorded in the contract before and after:

```bash
version() { q wasm contract-state raw "$CONTRACT" "$(printf contract_info | xxd -p)" | jq -r .data | base64 -d; echo; }
version
export NEW_WASM=<NEW_WASM>
send 4000000 "$KEY" wasm store "$NEW_WASM"
export NEW_CODE_ID=$(jq -r '.events[] | select(.type=="store_code") | .attributes[] | select(.key=="code_id") | .value' last-tx.json | head -n 1)
```

Check the new code against its checksum as in "Store", then migrate from your key, which is the admin:

```bash
send 400000 "$KEY" wasm migrate "$CONTRACT" "$NEW_CODE_ID" '{}'
version
q wasm contract "$CONTRACT" | jq -c '.contract_info | {code_id, admin}'
q wasm contract-history "$CONTRACT" | jq -c '.entries | map({operation, code_id})'
```

A migrate from a single key used 150876 gas. The contract keeps its address, writers, config and instances. A migrate sent by any other account fails with `can not migrate: unauthorized`. A migrate to a lower version fails with `Cannot migrate from newer version`, and that failed transaction still pays its fee. A release that changes how state is stored has to convert it inside its `migrate`.

## Pause and roll back

`SetPaused` is owner only and refuses `RegisterInstance` and nothing else: deregistering, pruning, the owner's commands and every query still work, and expired instances stay hidden. While paused, gateways keep their last read of the registry, their writes fail and they back off. Entries also keep ageing, so a long pause lets them expire after 16200 blocks.

```bash
send 300000 "$KEY" wasm execute "$CONTRACT" '{"set_paused":{"paused":true}}'
q wasm contract-state smart "$CONTRACT" '{"config":{}}' | jq '.data.paused'
send 300000 "$KEY" wasm execute "$CONTRACT" '{"set_paused":{"paused":false}}'
```

A migrate cannot go back to an older version. To roll back a faulty release, build the previous source again under a higher version number and migrate to that. Keep every wasm you store, with its checksum. The contract holds no funds, so the worst outcome of a bad release is wrong or missing registry entries, which gateways treat as no peers.

## Handing the admin to a multisig or to governance

Until you hand it over, your personal key is the admin. `set-contract-admin` is one transaction from the current admin and changes nothing else: the contract keeps its address, code, writers, config and instances. The `owner` stays your key, because `set-contract-admin` does not move the owner. There are two sound targets, and each can follow the other later:

- A 2-of-3 multisig. An upgrade is one transaction signed by two operators and costs a few hundred thousand ngonka. A fix for a bug in the registry can ship the same day. The multisig can hand the admin to governance later with `set-contract-admin`.
- The governance module account. Every upgrade is a proposal: a deposit of 500 GNK (1000 GNK expedited), 48 h of voting (12 h expedited) and a vote that can fail. Mainnet already runs a contract this way (proposal 95), and nobody can change the code alone, but a bug cannot be fixed within a day. The registry holds no funds and the load data that gateways exchange through it is shadow-only today, so a same-day fix is worth more than the stronger guarantee; governance suits a registry that has settled.

Keep the owner and the admin on separate keys after the hand-over, so that one stolen key does not control both the registry's data and its code. Both routes name the governance module account at some point, so read its address once:

```bash
export GOV=$(q auth module-account gov | jq -r '.account.value.address')
```

### Hand the admin to a multisig

Create the multisig from three ordinary keys that already exist in the keyring:

```bash
export ADMIN_KEY=<ADMIN_KEY>
export SIGNER_1=<SIGNER_1> SIGNER_2=<SIGNER_2> SIGNER_3=<SIGNER_3>
inferenced keys add "$ADMIN_KEY" --multisig "$SIGNER_1,$SIGNER_2,$SIGNER_3" --multisig-threshold 2 --keyring-backend "$KEYRING_BACKEND"
export ADMIN=$(inferenced keys show "$ADMIN_KEY" -a --keyring-backend "$KEYRING_BACKEND")
```

Each signer holds one private key, but every machine that signs needs the public keys of all three to rebuild the same multisig address. The keys are sorted, so the order in `--multisig` does not matter. On the machine that holds a signer key, print its public key and hand it to the others, who import it:

```bash
inferenced keys show "$SIGNER_2" --pubkey --keyring-backend "$KEYRING_BACKEND"
inferenced keys add "$SIGNER_2" --pubkey '<PUBKEY_JSON>' --keyring-backend "$KEYRING_BACKEND"
```

A multisig account must hold funds before its first transaction, because a transaction needs the account number. The multisig pays 400000 per migrate and 300000 per `set-contract-admin`, so 1000000 covers an upgrade and a later hand-over to governance. From your key this costs 1500000 ngonka: the 1000000 sent, 200000 for the send and 300000 for `set-contract-admin`; each later store of new code costs it another 4000000. Send the funds, then make the multisig the admin:

```bash
send 200000 "$KEY" bank send "$KEY" "$ADMIN" 1000000ngonka
send 300000 "$KEY" wasm set-contract-admin "$CONTRACT" "$ADMIN"
q wasm contract "$CONTRACT" | jq -r '.contract_info.admin'
```

A `set-contract-admin` from your key used 72139 gas. From now on only the multisig can migrate. `msign` builds the transaction for the multisig address, signs it with two signer keys, combines the signatures and broadcasts it. With the signers on different machines, run the two `tx sign` lines on their own machines, which must use `--sign-mode amino-json`, and copy the files `sig-1.json` and `sig-2.json` to the machine that combines them. Store a version above the one the contract runs with your key and read its code id into `NEW_CODE_ID` as in "Upgrade by migrate", then migrate:

```bash
msign() {
  local gas="$1" out; shift
  local flags=(--node "$NODE" --chain-id "$CHAIN_ID" --keyring-backend "$KEYRING_BACKEND")
  inferenced tx "$@" --from "$ADMIN" --gas "$gas" --fees "${gas}ngonka" --generate-only "${flags[@]}" | grep -v '^WARNING' > unsigned.json
  inferenced tx sign unsigned.json --from "$SIGNER_1" --multisig "$ADMIN" --sign-mode amino-json "${flags[@]}" --output-document sig-1.json
  inferenced tx sign unsigned.json --from "$SIGNER_2" --multisig "$ADMIN" --sign-mode amino-json "${flags[@]}" --output-document sig-2.json
  inferenced tx multisign unsigned.json "$ADMIN_KEY" sig-1.json sig-2.json "${flags[@]}" | grep -v '^WARNING' > signed.json
  out=$(inferenced tx broadcast signed.json --broadcast-mode sync -o json "${flags[@]}" | grep -v '^WARNING')
  [ "$(jq -r .code <<<"$out" 2>/dev/null)" = 0 ] || { echo "$out"; return 1; }
  wait_tx "$(jq -r .txhash <<<"$out")"
}
msign 400000 wasm migrate "$CONTRACT" "$NEW_CODE_ID" '{}'
version
q wasm contract "$CONTRACT" | jq -c '.contract_info | {code_id, admin}'
q wasm contract-history "$CONTRACT" | jq -c '.entries | map({operation, code_id})'
```

A multisig migrate used between 164138 and 182425 gas and a `set-contract-admin` signed by the multisig 85899. To hand the admin on to governance later, the multisig signs `set-contract-admin`; after that only a proposal can migrate:

```bash
msign 300000 wasm set-contract-admin "$CONTRACT" "$GOV"
q wasm contract "$CONTRACT" | jq -r '.contract_info.admin'
```

### Hand the admin to governance

This is an alternative to the multisig, so run it on a contract that your key still administers, not on one that the multisig holds: the contract from above if you have not handed it over, otherwise a second one made with the commands under "Instantiate". The upgrade is a proposal whose message is sent by the governance account. Your key submits the proposal, so it must hold the deposit and the fees on top of it: 300000 ngonka for `set-contract-admin`, 600000 for the proposal, and 300000 for each vote or top-up of the deposit it sends, and 4000000 to store the new code. Store a version above the one the contract runs as in "Upgrade by migrate", hand the admin over, write the proposal and submit it with at least the minimum deposit:

```bash
export CONTRACT=<CONTRACT>
export DEPOSIT=500000000000ngonka
send 300000 "$KEY" wasm set-contract-admin "$CONTRACT" "$GOV"
jq -n --arg gov "$GOV" --arg contract "$CONTRACT" --arg code "$NEW_CODE_ID" --arg deposit "$DEPOSIT" '{messages: [{"@type": "/cosmwasm.wasm.v1.MsgMigrateContract", sender: $gov, contract: $contract, code_id: $code, msg: {}}], metadata: "", deposit: $deposit, title: "Migrate gateway-registry", summary: ("Migrate the gateway-registry contract to code id " + $code), expedited: false}' > proposal.json
send 600000 "$KEY" gov submit-proposal proposal.json
export PROPOSAL_ID=$(jq -r '.events[] | select(.type=="submit_proposal") | .attributes[] | select(.key=="proposal_id") | .value' last-tx.json | head -n 1)
q gov proposal "$PROPOSAL_ID" | jq -c '.proposal | {status, voting_end_time}'
```

If the deposit sent with the proposal is below the minimum, the proposal waits in the deposit period (up to 24 h on mainnet) until anyone tops it up with `send 300000 "$KEY" gov deposit "$PROPOSAL_ID" <AMOUNT>ngonka`. Validators and delegators vote with `gov vote`; follow the vote with `gov tally` and `gov proposal`:

```bash
export VOTER_KEY=<VOTER_KEY>
send 300000 "$VOTER_KEY" gov vote "$PROPOSAL_ID" yes
q gov tally "$PROPOSAL_ID" | jq -c '.tally'
```

When the voting period has ended (the `voting_end_time` printed at submission), read the result and the contract:

```bash
q gov proposal "$PROPOSAL_ID" | jq -r '.proposal.status'
q wasm contract "$CONTRACT" | jq -c '.contract_info | {code_id, admin}'
```

A proposal that passes migrates the contract when voting ends, and the deposit is returned. A proposal that is rejected or has no quorum does not. Submitting a proposal used 185311 gas, a deposit 128038 and a vote 69063.
