#!/usr/bin/env bash

source ./scripts/core.sh

if ! snapshot_available; then
  warn "Snapshot not available in this cluster"
  echo
  exit 0
fi

get_node_info_short
if [ "$SERVICE" == "" ]; then
  echo "=> Select a THORNode service to restore a snapshot"
  menu thornode thornode bifrost midgard binance-smart-daemon bitcoin-daemon bitcoin-cash-daemon dogecoin-daemon ethereum-daemon litecoin-daemon gaia-daemon avalanche-daemon base-daemon xrp-daemon tron-daemon monero-daemon decred-daemon
  SERVICE=$MENU_SELECTED
  echo
fi

SNAPSHOT_NAME=$SERVICE
if [[ -n $SNAPSHOT_SUFFIX ]]; then
  SNAPSHOT_NAME=$SNAPSHOT_NAME-$SNAPSHOT_SUFFIX
fi

if ! kubectl -n "$NAME" get volumesnapshot "$SNAPSHOT_NAME" >/dev/null 2>&1; then
  warn "No snapshot $SNAPSHOT_NAME found for that service $SERVICE"
  echo
  exit 0
fi

if [ "$SERVICE" == "midgard" ]; then
  PVC="data-midgard-timescaledb-0"
else
  PVC=$SERVICE
fi

if ! kubectl -n "$NAME" get pvc "$PVC" >/dev/null 2>&1; then
  warn "Volume $PVC not found"
  echo
  exit 0
fi

echo "=> Restoring service $boldyellow$SERVICE$reset of a THORNode named $boldyellow$NAME$reset from snapshot"
echo
warn "Destructive command, be careful, your service data volume data will be wiped out and restarted from a snapshot"
confirm

echo "=> Snapshot will be restored from snapshot named: $red$SNAPSHOT_NAME$reset"
confirm

case "$SERVICE" in
  "thornode")
    disable_cosmosfullnode thornode thornode
    ;;
  "bifrost")
    disable_cosmosfullnode thornode bifrost
    ;;
  "gaia-daemon")
    disable_cosmosfullnode gaia-daemon gaia-daemon
    ;;
  "midgard")
    kubectl scale -n "$NAME" --replicas=0 sts/midgard-timescaledb --timeout=5m
    kubectl wait --for=delete pods midgard-timescaledb-0 -n "$NAME" --timeout=5m >/dev/null 2>&1 || true
    ;;
  *)
    kubectl scale -n "$NAME" --replicas=0 deploy/"$SERVICE" --timeout=5m
    kubectl wait --for=delete pods -l app.kubernetes.io/name="$SERVICE" -n "$NAME" --timeout=5m >/dev/null 2>&1 || true
    ;;
esac

kubectl -n "$NAME" get pvc "$PVC" -o json |
  jq 'del(.spec.volumeName,.metadata.annotations,.metadata.managedFields,.metadata.uid,.metadata.resourceVersion,.metadata.creationTimestamp)' |
  jq ".spec += {dataSource: {name: \"$SNAPSHOT_NAME\" ,kind: \"VolumeSnapshot\", apiGroup: \"snapshot.storage.k8s.io\"}}" |
  kubectl -n "$NAME" replace --force -f -

case "$SERVICE" in
  "thornode")
    enable_cosmosfullnode thornode thornode
    ;;
  "bifrost")
    enable_cosmosfullnode thornode bifrost
    ;;
  "gaia-daemon")
    enable_cosmosfullnode gaia-daemon gaia-daemon
    ;;
  "midgard")
    kubectl scale -n "$NAME" --replicas=1 sts/midgard-timescaledb --timeout=5m
    ;;
  *)
    kubectl scale -n "$NAME" --replicas=1 deploy/"$SERVICE" --timeout=5m
    ;;
esac

echo "Snapshot for $boldgreen$SERVICE$reset restored"
