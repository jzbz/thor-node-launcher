#!/bin/bash
# Differential /check_tx probe: sends the same unsigned txs to a reference (network)
# node and to the node under test, and diffs (code, codespace, gas_used).
#
# Usage:
#   NETWORK_RPC=https://cosmos-rpc.polkachu.com LOCAL_RPC=http://localhost:26657 ./check_tx_probe.sh
#
# Exit code 1 if any probe differs.

set -uo pipefail

NETWORK_RPC="${NETWORK_RPC:-https://cosmos-rpc.polkachu.com}"
LOCAL_RPC="${LOCAL_RPC:-http://localhost:26657}"
PROBES="${PROBES:-$(dirname "$0")/check_tx_probes.txt}"

summarize() {
  python3 -c 'import sys, json
try:
    r = json.load(sys.stdin)["result"]
    print(r["code"], r.get("codespace"), r["gas_used"])
except Exception:
    print("ERR")'
}

check_tx() {
  local rpc="$1" hex="$2" body
  body="$(curl -s -m 25 -A curl/8 "${rpc}/check_tx?tx=0x${hex}" || true)"
  summarize <<<"${body}"
}

fail=0
printf "%-26s %-6s | %-22s | %-22s\n" probe bytes network local
while IFS='|' read -r name b64; do
  if [[ -z ${name} ]]; then
    continue
  fi
  hex="$(base64 -d <<<"${b64}" | xxd -p | tr -d '\n' || true)"
  size=$((${#hex} / 2))
  net="$(check_tx "${NETWORK_RPC}" "${hex}")"
  loc="$(check_tx "${LOCAL_RPC}" "${hex}")"
  flag=""
  if [[ ${net} != "${loc}" ]]; then
    flag="  <-- DIFF"
    fail=1
  fi
  printf "%-26s %-6s | %-22s | %-22s%s\n" "${name}" "${size}" "${net}" "${loc}" "${flag}"
  sleep 0.3
done <"${PROBES}"

exit "${fail}"
