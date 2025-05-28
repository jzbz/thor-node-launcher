#!/usr/bin/env bash

set -e

source ./scripts/core.sh

get_node_info_short

GATEWAY=$(kubectl -n "${NAME}" get configmap gateway-external-ip -o jsonpath="{.data.externalIP}")
IP_ADDRESS="${IP_ADDRESS:-${GATEWAY}}"

echo "=> Setting THORNode IP address"
thornode_exec /kube-scripts/set-ip-address.sh "$IP_ADDRESS"
sleep 5
echo THORNode IP address updated to "${IP_ADDRESS}"
