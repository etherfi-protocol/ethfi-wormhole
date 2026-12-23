#!/usr/bin/env bash
# Storage-layout check for the ETHFI OFT controls upgrade.
#
# 1. forge inspect: the upgradeable contracts keep zero sequential storage slots. All state, old and
#    new, lives in ERC-7201 namespaces, so an upgrade cannot shift a slot.
# 2. Every erc7201 annotation in src/OFT/controls and the LayerZero modules matches its constant (cast
#    index-erc7201).
# 3. cast storage: on each live proxy, the first slots of every new namespace are empty, so the new
#    code starts from zero state. Chains whose RPC env var is unset are skipped.
#
# Usage: script/oft-controls/check-storage-layout.sh
# Reads MAINNET_RPC_URL, OP_RPC, ARBITRUM_RPC, BASE_RPC. Point them at anvil forks or a node.
# Read-only.
set -euo pipefail

cd "$(dirname "$0")/../.."

fail=0

contracts=(
  "src/OFT/EtherfiOFTAdapterUpgradeable.sol:EtherfiOFTAdapterUpgradeable"
  "src/OFT/OFTUpgradeable.sol:OFTUpgradeable"
  "src/token/EthfiL2Token.sol:EthfiL2Token"
)
for c in "${contracts[@]}"; do
  count=$(forge inspect "$c" storageLayout --json | jq '.storage | length')
  if [[ "$count" != "0" ]]; then
    echo "FAIL $c has $count sequential storage slots"
    fail=1
  else
    echo "ok   $c: no sequential storage"
  fi
done

namespaces=()
while IFS= read -r file; do
  while IFS= read -r id; do
    expected=$(cast index-erc7201 "$id")
    if grep -q "${expected#0x}" "$file"; then
      echo "ok   $id = $expected ($file)"
      namespaces+=("$expected")
    else
      echo "FAIL $id: $expected is not the constant in $file"
      fail=1
    fi
  done < <(grep -o 'erc7201:[A-Za-z0-9._]*' "$file" | cut -d: -f2)
done < <(find src/OFT/controls -name '*.sol' | sort)
# LayerZero modules (utils-upgradeable-evm-contracts 4.0.27): their annotations must match too.
lz=node_modules/@layerzerolabs/utils-upgradeable-evm-contracts/contracts
for module in allowlist/AllowlistBaseUpgradeable credit-redirect/CreditRedirectBaseUpgradeable \
  rate-limiter/RateLimiterBaseUpgradeable; do
  file="$lz/$module.sol"
  id=$(grep -o 'erc7201:[A-Za-z0-9._]*' "$file" | cut -d: -f2)
  expected=$(cast index-erc7201 "$id")
  if grep -qi "${expected#0x}" "$file"; then
    echo "ok   $id = $expected ($module)"
    namespaces+=("$expected")
  else
    echo "FAIL $id: $expected is not the constant in $file"
    fail=1
  fi
done

zero=0x$(printf '0%.0s' {1..64})
oft=0xe0080d2F853ecDdbd81A643dC10DA075Df26fD3f
proxies=(
  "MAINNET_RPC_URL ethereum-lockbox $oft"
  "OP_RPC optimism-oft $oft"
  "ARBITRUM_RPC arbitrum-token 0x7189fb5B6504bbfF6a852B13B7B82a3c118fDc27"
  "BASE_RPC base-token 0x6C240DDA6b5c336DF09A4D011139beAAa1eA2Aa2"
)
for entry in "${proxies[@]}"; do
  read -r rpc_var label proxy <<<"$entry"
  if [[ -z "${!rpc_var:-}" ]]; then
    echo "skip $label: $rpc_var not set"
    continue
  fi
  used=0
  for base in "${namespaces[@]}"; do
    for offset in 0 1 2 3 4 5; do
      # ERC-7201 bases end in 0x00, so the first slots only change the last byte.
      slot="${base%??}0${offset}"
      value=$(cast storage "$proxy" "$slot" --rpc-url "${!rpc_var}")
      if [[ "$value" != "$zero" ]]; then
        echo "FAIL $label: slot $slot is in use ($value)"
        used=1
        fail=1
      fi
    done
  done
  [[ "$used" == "0" ]] && echo "ok   $label: ${#namespaces[@]} new namespaces are empty"
done

exit "$fail"
