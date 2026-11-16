#!/usr/bin/env bash

source ./scripts/core.sh

get_node_info_short
get_txids

echo "=> Attempting re-observe of the following outbound transactions:"
echo "${TXIDS}"
echo
confirm

thornode_tx /kube-scripts/observe-tx-outs.sh "${TXIDS}"
