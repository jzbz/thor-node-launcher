#!/usr/bin/env bash
set -euo pipefail

MODE="${1:-ready}"
APP_DIR="${DCRD_APPDATA:-/home/decred/.dcrd}"
NET="${NET:-mainnet}"
RPC_USER="${RPC_USER:-thorchain}"
RPC_PASS="${RPC_PASS:-password}"
RPC_CERT="${DCRD_RPCCERT:-${APP_DIR}/rpc.cert}"

DEFAULT_RPC_PORT="9109"
case "${NET}" in
  testnet|testnet3) DEFAULT_RPC_PORT="19109" ;;
  regnet|mocknet)   DEFAULT_RPC_PORT="19561" ;;
esac
RPC_PORT="${RPC_PORT:-${DEFAULT_RPC_PORT}}"

RESP="$(curl -fsS --max-time 4 \
  --cacert "${RPC_CERT}" \
  -u "${RPC_USER}:${RPC_PASS}" \
  -H 'content-type: application/json' \
  --data-binary '{"jsonrpc":"1.0","id":"probe","method":"getblockchaininfo","params":[]}' \
  "https://127.0.0.1:${RPC_PORT}/")"

if [ "${MODE}" = "live" ]; then
  echo "${RESP}" | jq -e '.error == null and .result.blocks != null' >/dev/null
  exit 0
fi

echo "${RESP}" | jq -e '.error == null and .result.initialblockdownload == false' >/dev/null
