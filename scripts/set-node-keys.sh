#!/usr/bin/env bash

set -e

source ./scripts/core.sh

get_node_info_short

echo "=> Setting THORNode keys"
# The in-pod script blocks until the transaction is confirmed in a block and
# exits non-zero otherwise, which aborts here via set -e - so the success line
# is only printed for a confirmed on-chain update, and the fixed sleep it
# replaced is unnecessary.
thornode_tx /kube-scripts/set-node-keys.sh
echo "THORNode keys updated (confirmed on-chain)"
