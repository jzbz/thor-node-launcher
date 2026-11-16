#!/usr/bin/env bash

set -e

source ./scripts/core.sh

get_node_info_short

# External IP to announce, in priority order: an explicit IP_ADDRESS override; the
# gateway's ConfigMap (gateway enabled); then thornode's own ip-init ConfigMap, which
# global.externalIP populates when the gateway is disabled. `|| true` tolerates an
# absent ConfigMap under `set -e` (a disabled gateway has no gateway-external-ip).
if [[ -z ${IP_ADDRESS-} ]]; then
  IP_ADDRESS=$(kubectl -n "${NAME}" get configmap gateway-external-ip -o jsonpath="{.data.externalIP}" 2>/dev/null || true)
  [[ -n $IP_ADDRESS ]] || IP_ADDRESS=$(kubectl -n "${NAME}" get configmap thornode-external-ip -o jsonpath="{.data.externalIP}" 2>/dev/null || true)
fi
if [[ -z $IP_ADDRESS ]]; then
  echo "=> ERROR: no external IP found; set IP_ADDRESS=<ip>, enable the gateway, or set global.externalIP" >&2
  exit 1
fi

echo "=> Setting THORNode IP address"
# The in-pod script blocks until the transaction is confirmed in a block and
# exits non-zero otherwise, which aborts here via set -e - so the success line
# below is only printed for a confirmed on-chain update, and the fixed sleep
# it replaced is unnecessary.
thornode_tx /kube-scripts/set-ip-address.sh "$IP_ADDRESS"
echo "THORNode IP address updated to ${IP_ADDRESS} (confirmed on-chain)"
