#!/usr/bin/env bash

set -e

source ./scripts/core.sh

get_node_info_short

echo "=> Setting THORNode version"
thornode_tx /kube-scripts/set-version.sh
echo "THORNode version updated (confirmed on-chain)"

display_status
