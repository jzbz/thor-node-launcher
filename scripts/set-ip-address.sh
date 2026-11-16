#!/usr/bin/env bash

set -e

source ./scripts/core.sh

get_node_info_short

GATEWAY=$(kubectl -n "${NAME}" get configmap gateway-external-ip -o jsonpath="{.data.externalIP}")
IP_ADDRESS="${IP_ADDRESS:-${GATEWAY}}"

echo "=> Setting THORNode IP address"
# The in-pod script blocks until the transaction is confirmed in a block and
# exits non-zero otherwise, which aborts here via set -e - so the success line
# below is only printed for a confirmed on-chain update, and the fixed sleep
# it replaced is unnecessary.
thornode_tx /kube-scripts/set-ip-address.sh "$IP_ADDRESS"
echo "THORNode IP address updated to ${IP_ADDRESS} (confirmed on-chain)"
