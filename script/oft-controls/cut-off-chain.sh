#!/usr/bin/env bash
# Builds the transactions that cut one compromised chain off from every other ETHFI chain.
#
# Usage: COMPROMISED_EID=<LayerZero endpoint id> script/oft-controls/cut-off-chain.sh
#
# Runs CutOffChain.s.sol on every chain in config.json except the compromised one. A chain that fails
# does not stop the others. Exits 1 and names every chain that needs attention. Sends nothing.
# Reads the RPC variables named in config.json. Files: output/oft-controls/cut-off-<eid>/.
set -euo pipefail

cd "$(dirname "$0")/../.."

: "${COMPROMISED_EID:?set COMPROMISED_EID to the LayerZero endpoint id of the compromised chain}"
[[ "$COMPROMISED_EID" =~ ^[1-9][0-9]*$ ]] || {
  echo "COMPROMISED_EID must be a number" >&2
  exit 1
}
export COMPROMISED_EID
config="${OFT_CONTROLS_CONFIG:-script/oft-controls/config.json}"
out="${OFT_CONTROLS_OUT:-output/oft-controls}/cut-off-$COMPROMISED_EID"
log="$(mktemp)"
trap 'rm -f "$log"' EXIT

chains="$(jq -r '.chains | to_entries[] | "\(.key) \(.value.eid)"' "$config")"
lanes=0
summary=()
attention=()

while read -r name eid; do
  # A file from an earlier run must not look like the result of this one.
  rm -f "${out:?}/${name:?}"-[12]-*.json
  if [[ "$eid" == "$COMPROMISED_EID" ]]; then
    summary+=("$name: compromised chain, skipped")
    continue
  fi
  echo
  echo "=== $name ==="
  # The filter keeps RPC URLs out of the output.
  if TARGET_CHAIN="$name" forge script script/oft-controls/CutOffChain.s.sol 2>&1 </dev/null |
    sed -E 's#(https?|wss?)://[^[:space:]"]+#<rpc url>#g' | tee "$log"; then
    result="$(sed -n 's/^ *RESULT //p' "$log")"
  else
    result="failed"
  fi
  case "$result" in
  ready)
    lanes=$((lanes + 1))
    summary+=("$name: ready")
    ;;
  "no live lane"*)
    summary+=("$name: $result")
    ;;
  "not upgraded"*)
    lanes=$((lanes + 1))
    attention+=("$name: $result")
    ;;
  *)
    attention+=("$name: FAILED, no transactions built, see the output above")
    ;;
  esac
done <<<"$chains"

echo
echo "=== Summary for compromised endpoint id $COMPROMISED_EID ==="
for line in "${summary[@]+"${summary[@]}"}"; do echo "  $line"; done
for line in "${attention[@]+"${attention[@]}"}"; do echo "  NEEDS ATTENTION $line"; done
if [[ "$lanes" == 0 ]]; then
  echo "  NEEDS ATTENTION no chain has a lane to $COMPROMISED_EID: check the endpoint id"
  exit 1
fi
echo "  Files: $out"
[[ "${#attention[@]}" == 0 ]]
