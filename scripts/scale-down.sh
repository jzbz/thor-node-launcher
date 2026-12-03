#!/usr/bin/env bash

source ./scripts/core.sh

get_node_info_short

if [[ -z $SERVICE ]]; then
  echo "=> Select service to scale down (or 'all')"
  menu thornode thornode bifrost all gateway midgard midgard-timescaledb gaia-daemon ethereum-daemon bitcoin-daemon litecoin-daemon bitcoin-cash-daemon dogecoin-daemon avalanche-daemon binance-smart-daemon base-daemon xrp-daemon tron-daemon cardano-daemon zcash-daemon monero-daemon
  SERVICE=$MENU_SELECTED
  echo
fi

# Resolve short aliases like "gaia" -> "gaia-daemon" by checking the namespace.
resolve_service() {
  local s=$1
  # bifrost and thornode are handled specially (both live inside the thornode CFN)
  if [[ $s == "bifrost" ]] || [[ $s == "thornode" ]] || [[ $s == "all" ]]; then
    echo "$s"
    return 0
  fi
  if kubectl -n "$NAME" get cosmosfullnode "$s" >/dev/null 2>&1 ||
    kubectl -n "$NAME" get deploy "$s" >/dev/null 2>&1 ||
    kubectl -n "$NAME" get sts "$s" >/dev/null 2>&1; then
    echo "$s"
    return 0
  fi
  if kubectl -n "$NAME" get cosmosfullnode "${s}-daemon" >/dev/null 2>&1 ||
    kubectl -n "$NAME" get deploy "${s}-daemon" >/dev/null 2>&1 ||
    kubectl -n "$NAME" get sts "${s}-daemon" >/dev/null 2>&1; then
    echo "${s}-daemon"
    return 0
  fi
  return 1
}

scale_down_one() {
  local svc=$1
  if [[ $svc == "bifrost" ]]; then
    echo "=> Scaling down ${boldyellow}bifrost${reset} in ${boldyellow}${NAME}${reset}"
    disable_cosmosfullnode thornode bifrost
  elif kubectl -n "$NAME" get cosmosfullnode "$svc" >/dev/null 2>&1; then
    echo "=> Scaling down CosmosFullNode ${boldyellow}${svc}${reset} in ${boldyellow}${NAME}${reset}"
    disable_cosmosfullnode "$svc" "$svc"
  elif kubectl -n "$NAME" get deploy "$svc" >/dev/null 2>&1; then
    echo "=> Scaling down deployment ${boldyellow}${svc}${reset} in ${boldyellow}${NAME}${reset}"
    kubectl -n "$NAME" scale --replicas=0 "deploy/$svc"
  elif kubectl -n "$NAME" get sts "$svc" >/dev/null 2>&1; then
    echo "=> Scaling down statefulset ${boldyellow}${svc}${reset} in ${boldyellow}${NAME}${reset}"
    kubectl -n "$NAME" scale --replicas=0 "sts/$svc"
  else
    warn "Service '$svc' not found in namespace '$NAME' (no CosmosFullNode, Deployment, or StatefulSet)"
    return 1
  fi
}

if [[ $SERVICE == "all" ]]; then
  echo "=> Scaling down ${red}ALL${reset} workloads in ${boldyellow}${NAME}${reset}"
  confirm
  for cfn in $(kubectl -n "$NAME" get cosmosfullnode -o jsonpath='{.items[*].metadata.name}' 2>/dev/null); do
    disable_cosmosfullnode "$cfn" "$cfn"
    # thornode CFN also hosts bifrost as an additionalVersionedPod
    if [[ $cfn == "thornode" ]] && kubectl -n "$NAME" get pod bifrost-0 >/dev/null 2>&1; then
      disable_cosmosfullnode thornode bifrost
    fi
  done
  for d in $(kubectl -n "$NAME" get deploy -o jsonpath='{.items[*].metadata.name}' 2>/dev/null); do
    kubectl -n "$NAME" scale --replicas=0 "deploy/$d"
  done
  for s in $(kubectl -n "$NAME" get sts -o jsonpath='{.items[*].metadata.name}' 2>/dev/null); do
    kubectl -n "$NAME" scale --replicas=0 "sts/$s"
  done
  exit 0
fi

_input=$SERVICE
SERVICE=$(resolve_service "$SERVICE")
if [[ -z $SERVICE ]]; then
  die "Service '$_input' not found in namespace '$NAME'"
fi

# Name the target before asking: SERVICE may come from the environment, and
# resolve_service may have expanded an alias.
echo "=> Scaling down ${boldyellow}${SERVICE}${reset} of a THORNode named ${boldyellow}${NAME}${reset}"
confirm
scale_down_one "$SERVICE"
