#!/usr/bin/env bash

set -e

source ./scripts/core.sh

get_node_info_short

echo "=> Pausing node global halt from a THORNode named $boldyellow$NAME$reset"
confirm

thornode_tx /kube-scripts/pause.sh
echo "THORChain paused (confirmed on-chain)"

display_status
