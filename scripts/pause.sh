#!/usr/bin/env bash

set -e

source ./scripts/core.sh

get_node_info_short

echo "=> Pausing node global halt from a THORNode named $boldyellow$NAME$reset"
confirm

thornode_exec /kube-scripts/pause.sh
sleep 5
echo THORChain paused

display_status
