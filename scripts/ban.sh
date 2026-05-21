#!/usr/bin/env bash

source ./scripts/core.sh

get_node_info_short
get_node_address

# Lightweight format check before we waste a kubectl exec on garbage input.
if ! [[ $NODE_ADDRESS =~ ^thor1[a-z0-9]{38}$ ]]; then
  die "'$NODE_ADDRESS' does not look like a THORChain address (expected thor1 + 38 chars)"
fi

# Match against the node set as seen by THIS thornode and confirm the target
# is in a status the ban handler will accept. thornode's handler_ban.go accepts
# Active or Standby; Disabled/Whitelisted/Unknown are rejected on-chain, so
# refusing them here avoids broadcasting a tx that will fail.
echo "=> Checking $NODE_ADDRESS against the local node's /thorchain/nodes list..."
record=$(thornode_exec curl -s http://localhost:1317/thorchain/nodes |
  tr -d '\r' |
  jq --arg a "$NODE_ADDRESS" '.[] | select(.node_address == $a)')

if [[ -z $record ]]; then
  die "$NODE_ADDRESS is not present in this node's /thorchain/nodes list"
fi

status=$(echo "$record" | jq -r '.status // "Unknown"')
if [[ $status != "Active" && $status != "Standby" ]]; then
  die "$NODE_ADDRESS exists but its status is '$status' — ban only applies to Active or Standby participants"
fi

ip=$(echo "$record" | jq -r '.ip_address // "unknown"')
slash=$(echo "$record" | jq -r '.slash_points // 0')
operator=$(echo "$record" | jq -r '.node_operator_address // "unknown"')

echo
echo "=> Target confirmed ${status}:"
echo "     address  : ${boldyellow}${NODE_ADDRESS}${reset}"
echo "     ip       : ${ip}"
echo "     slash    : ${slash}"
echo "     operator : ${operator}"
echo
echo "=> Banning a node costs 0.1% of minimum bond."
confirm

thornode_exec /kube-scripts/ban.sh "$NODE_ADDRESS"
