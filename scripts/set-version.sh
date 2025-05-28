#!/usr/bin/env bash

set -e

source ./scripts/core.sh

get_node_info_short

echo "=> Setting THORNode version"
thornode_exec /kube-scripts/retry.sh /kube-scripts/set-version.sh
sleep 5
echo THORNode version updated

display_status
