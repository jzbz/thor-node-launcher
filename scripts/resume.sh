#!/usr/bin/env bash

set -e

source ./scripts/core.sh

get_node_info_short

echo "=> Resuming node global halt from a THORNode named $boldyellow$NAME$reset"
confirm

thornode_tx /kube-scripts/resume.sh
echo "THORChain resumed (confirmed on-chain)"

display_status
