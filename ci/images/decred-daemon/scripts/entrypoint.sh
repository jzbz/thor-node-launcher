#!/usr/bin/env bash
set -euo pipefail

APP_DIR="${DCRD_APPDATA:-/home/decred/.dcrd}"
NET="${NET:-mainnet}"
RPC_USER="${RPC_USER:-thorchain}"
RPC_PASS="${RPC_PASS:-password}"
RPC_CERT="${DCRD_RPCCERT:-${APP_DIR}/rpc.cert}"
RPC_KEY="${DCRD_RPCKEY:-${APP_DIR}/rpc.key}"

mkdir -p "${APP_DIR}"

NET_FLAG=""
DEFAULT_RPC_PORT="9109"
DEFAULT_P2P_PORT="9108"
case "${NET}" in
  mainnet)
    ;;
  testnet|testnet3)
    NET_FLAG="--testnet"
    DEFAULT_RPC_PORT="19109"
    DEFAULT_P2P_PORT="19108"
    ;;
  regnet|mocknet)
    NET_FLAG="--regnet"
    DEFAULT_RPC_PORT="19561"
    DEFAULT_P2P_PORT="19565"
    ;;
  *)
    echo "unsupported NET=${NET}" >&2
    exit 1
    ;;
esac

RPC_PORT="${RPC_PORT:-${DEFAULT_RPC_PORT}}"
P2P_PORT="${P2P_PORT:-${DEFAULT_P2P_PORT}}"

# Generate a SAN-equipped self-signed TLS certificate if not supplied via a
# Kubernetes Secret mounted at /etc/decred-tls/rpc.{cert,key}.
if [ ! -s "${RPC_CERT}" ] || [ ! -s "${RPC_KEY}" ]; then
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 \
    -keyout "${RPC_KEY}" -out "${RPC_CERT}" \
    -days 3650 -nodes \
    -subj "/CN=decred-daemon" \
    -addext "subjectAltName=DNS:decred-daemon,DNS:localhost,IP:127.0.0.1" >/dev/null 2>&1
  chmod 0600 "${RPC_KEY}"
  chmod 0644 "${RPC_CERT}"
fi

ARGS=(
  "--appdata=${APP_DIR}"
  "--txindex"
  "--rpcuser=${RPC_USER}"
  "--rpcpass=${RPC_PASS}"
  "--rpclisten=0.0.0.0:${RPC_PORT}"
  "--listen=0.0.0.0:${P2P_PORT}"
  "--rpccert=${RPC_CERT}"
  "--rpckey=${RPC_KEY}"
  "--altdnsnames=decred-daemon,localhost"
)

if [ -n "${NET_FLAG}" ]; then
  ARGS+=("${NET_FLAG}")
fi

if [ "$#" -gt 0 ] && [ "$1" = "dcrd" ]; then
  shift
fi

exec dcrd "${ARGS[@]}" "$@"
