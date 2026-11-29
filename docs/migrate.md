# Mainnet upgrade steps

The admin key upgrades the contract in place: the address, config, writers and instances stay. `migrate` refuses code with another contract name or a version lower than the one on chain, so raise `version` in `Cargo.toml` for every release. A release that changes the storage layout also needs its own data migration in `migrate`.

## 0. Build

```bash
grep '^version' Cargo.toml
make build
cat artifacts/checksums.txt
```

## 1. Environment

Run steps 1 and 2 of [deployment.md](deployment.md), then:

```bash
export CONTRACT=gonka1w4dl8s3r7a9wmju5uq7sj9dpxpw006asm2q7qsvsp8machet2dxs7newc2

q wasm contract "$CONTRACT" | jq -c '.contract_info | {code_id, admin, label}'
q wasm contract-state raw "$CONTRACT" contract_info --ascii | jq -r '.data' | base64 -d; echo
q wasm contract-state smart "$CONTRACT" '{"config":{}}' | jq -c '.data' > config-before.json
q wasm contract-state smart "$CONTRACT" '{"writers":{"limit":100}}' | jq -c '.data' > writers-before.json
```

`admin` must equal `$ADDR`. The raw query prints the name and version on chain; the new `version` must not be lower.

## 2. Store

```bash
export WASM=artifacts/gateway_registry.wasm
send 4000000 "$KEY" wasm store "$WASM"
export NEW_CODE_ID=$(jq -r '.events[] | select(.type=="store_code") | .attributes[] | select(.key=="code_id") | .value' last-tx.json | head -n 1)
echo "$NEW_CODE_ID"

q wasm code-info "$NEW_CODE_ID" | jq -r '.checksum' | tr 'A-F' 'a-f'
shasum -a 256 "$WASM" | cut -d' ' -f1
```

## 3. Migrate

```bash
send 400000 "$KEY" wasm migrate "$CONTRACT" "$NEW_CODE_ID" '{}'
```

## 4. Check

```bash
q wasm contract "$CONTRACT" | jq -r '.contract_info.code_id'
q wasm contract-state raw "$CONTRACT" contract_info --ascii | jq -r '.data' | base64 -d; echo
diff config-before.json <(q wasm contract-state smart "$CONTRACT" '{"config":{}}' | jq -c '.data') && echo config unchanged
diff writers-before.json <(q wasm contract-state smart "$CONTRACT" '{"writers":{"limit":100}}' | jq -c '.data') && echo writers unchanged
```

`code_id` must be `$NEW_CODE_ID` and the version the one in `Cargo.toml`.

## 5. Result

```bash
echo "code_id=$NEW_CODE_ID contract=$CONTRACT sha256=$(shasum -a 256 "$WASM" | cut -d' ' -f1)"
rm -f last-tx.json config-before.json writers-before.json
```
