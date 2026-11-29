# Mainnet deploy steps

## 0. Build

```bash
make build
cat artifacts/checksums.txt
```

## 1. Environment

```bash
bash
cd ~/develop/GONKA-AI/gateway-registry

export INFERENCED="$(cd .. && pwd)/inferenced"
export CHAIN_ID=gonka-mainnet
export NODE=http://node1.gonka.ai:8000/chain-rpc/
export KEYRING_BACKEND=file
export KEY=treasury

q() { local out; out=$("$INFERENCED" query "$@" --node "$NODE" -o json) || return 1; grep -v '^WARNING' <<<"$out"; }
send() {
  local gas="$1" from="$2" out; shift 2
  out=$("$INFERENCED" tx "$@" --from "$from" --gas "$gas" --fees "${gas}ngonka" --node "$NODE" --chain-id "$CHAIN_ID" --keyring-backend "$KEYRING_BACKEND" --broadcast-mode sync --yes -o json | grep -v '^WARNING')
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

q wasm params
```

## 2. Key and balance

```bash
export ADDR=$("$INFERENCED" keys show "$KEY" -a --keyring-backend "$KEYRING_BACKEND")
echo "$ADDR"
q bank balances "$ADDR" | jq -c '.balances'
```

## 3. Store

```bash
export WASM=artifacts/gateway_registry.wasm
send 4000000 "$KEY" wasm store "$WASM"
export CODE_ID=$(jq -r '.events[] | select(.type=="store_code") | .attributes[] | select(.key=="code_id") | .value' last-tx.json | head -n 1)
echo "$CODE_ID"

q wasm code-info "$CODE_ID" | jq -r '.checksum' | tr 'A-F' 'a-f'
shasum -a 256 "$WASM" | cut -d' ' -f1
```

## 4. Instantiate

```bash
export INIT=$(jq -nc --arg owner "$ADDR" '{owner: $owner, writers: [], max_endpoint_len: 256, max_topics: 16, max_instances_per_address: 16, min_update_interval_blocks: 100}')
send 400000 "$KEY" wasm instantiate "$CODE_ID" "$INIT" --label gateway-registry --admin "$ADDR"
export CONTRACT=$(jq -r '.events[] | select(.type=="instantiate") | .attributes[] | select(.key=="_contract_address") | .value' last-tx.json | head -n 1)
echo "$CONTRACT"

q wasm contract "$CONTRACT" | jq -c '.contract_info | {code_id, creator, admin, label}'
q wasm contract-state smart "$CONTRACT" '{"config":{}}' | jq -c '.data'
```

## 5. Sync writers

```bash
export WRITERS=$(q inference params | jq -c '.params.devshard_escrow_params.allowed_creator_addresses')
send 600000 "$KEY" wasm execute "$CONTRACT" "$(jq -nc --argjson w "$WRITERS" '{sync_writers: {writers: $w}}')"
diff <(jq -r '.[]' <<<"$WRITERS" | sort) \
     <(q wasm contract-state smart "$CONTRACT" '{"writers":{"limit":100}}' | jq -r '.data[]' | sort) \
  && echo writers match the allowlist
```

## 6. Result

```bash
echo "code_id=$CODE_ID contract=$CONTRACT sha256=$(shasum -a 256 "$WASM" | cut -d' ' -f1)"
rm -f last-tx.json
```
