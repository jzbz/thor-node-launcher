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
# Surface the current BondSlashBan so the operator knows the per-vote slashing
# magnitude (applied to the target once the vote threshold is reached). The
# old "0.1% of minimum bond" wording referred to a voter-side cost that no
# longer exists.
echo "=> This is a ban-vote tx. When the vote threshold is reached, the target is slashed"
# Read BondSlashBan with -fsS so an exec/HTTP failure is distinguishable from an
# unset mimir; do NOT report "default applies" for a failed lookup before a
# punitive tx. thornode falls back to the default only for negative values, so a
# zero override is valid and intentionally disables the slash.
bond_slash_raw=$(thornode_exec curl -fsS http://localhost:1317/thorchain/mimir/key/BondSlashBan 2>/dev/null)
bond_slash_ok=$?
bond_slash=$(printf '%s' "$bond_slash_raw" | tr -d '\r\n')
if [[ $bond_slash_ok -ne 0 || ! $bond_slash =~ ^-?[0-9]+$ ]]; then
  echo "   BondSlashBan: could not read the mimir (RPC/exec error or malformed response) — on-chain value unknown."
elif [[ $bond_slash -lt 0 ]]; then
  echo "   BondSlashBan mimir override is unset (${bond_slash}); the default constant applies."
else
  rune=$(awk -v v="$bond_slash" 'BEGIN { printf "%.8f", v / 1e8 }')
  note=""
  [[ $bond_slash -eq 0 ]] && note=" (0 = slashing disabled)"
  echo "   BondSlashBan = ${bond_slash} base units (1e8) ≈ ${rune} RUNE — set via mimir.${note}"
fi
confirm

thornode_exec /kube-scripts/ban.sh "$NODE_ADDRESS"
