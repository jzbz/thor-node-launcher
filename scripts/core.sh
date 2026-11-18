#!/usr/bin/env bash

source ./scripts/menu.sh

# reset=$(tput sgr0)              # normal text
reset=$'\e[0m'                  # (works better sometimes)
bold=$(tput bold)               # make colors bold/bright
red="$bold$(tput setaf 1)"      # bright red text
green=$(tput setaf 2)           # dim green text
boldgreen="$bold$green"         # bright green text
fawn=$(tput setaf 3)            # dark yellow text
beige="$fawn"                   # dark yellow text
yellow="$bold$fawn"             # bright yellow text
boldyellow="$bold$yellow"       # bright yellow text
darkblue=$(tput setaf 4)        # dim blue text
blue="$bold$darkblue"           # bright blue text
purple=$(tput setaf 5)          # magenta text
magenta="$purple"               # magenta text
pink="$bold$purple"             # bright magenta text
darkcyan=$(tput setaf 6)        # dim cyan text
cyan="$bold$darkcyan"           # bright cyan text
gray=$(tput setaf 7)            # dim white text
darkgray="$bold"$(tput setaf 0) # bold black = dark gray text
white="$bold$gray"              # bright white text

warn() {
  echo >&2 "$boldyellow:: $*$reset"
}

die() {
  echo >&2 "$red:: $*$reset"
  exit 1
}

confirm() {
  if [ -z "${TC_NO_CONFIRM-}" ]; then
    echo -n "$boldyellow:: Are you sure? Confirm [y/n]: $reset"
    read -r ans
    if [ "${ans:-N}" != y ]; then
      exit 1
    fi
  fi
  echo
}

get_node_net() {
  if [ "$NET" != "" ]; then
    if [[ ! $NET =~ ^(mainnet|stagenet|chainnet)$ ]]; then
      die "Error NET variable=$NET. NET variable should be either 'mainnet', 'stagenet', or 'chainnet'."
    fi
    return
  fi
  echo "=> Select net"
  menu mainnet mainnet stagenet chainnet
  NET=$MENU_SELECTED
  echo
}

get_node_type() {
  [ "$TYPE" != "" ] && return
  echo "=> Select THORNode type"
  menu validator genesis validator fullnode daemons
  TYPE=$MENU_SELECTED
  echo
}

get_node_name() {
  [ "$NAME" != "" ] && return
  case $NET in
    "mainnet")
      NAME=thornode
      ;;
    "stagenet")
      NAME=thornode-stagenet
      ;;
    "chainnet")
      NAME=thornode-chainnet
      ;;
  esac
  read -r -p "=> Enter THORNode name [$NAME]: " name
  NAME=${name:-$NAME}
  echo
}

get_discord_channel() {
  [ "$DISCORD_CHANNEL" != "" ] && unset DISCORD_CHANNEL
  echo "=> Select THORNode relay channel: "
  menu mainnet mainnet devops
  DISCORD_CHANNEL=$MENU_SELECTED
  echo
}

get_discord_message() {
  [ "$DISCORD_MESSAGE" != "" ] && unset DISCORD_MESSAGE
  if [[ -z ${EDITOR} ]]; then
    # If EDITOR is not set, use read command
    read -r -p "=> Enter THORNode relay message: " discord_message
  else
    # If EDITOR is set, use an editor
    TMPFILE=$(mktemp)
    ${EDITOR} "${TMPFILE}"
    discord_message=$(<"${TMPFILE}")
    rm "${TMPFILE}"
  fi
  DISCORD_MESSAGE=${discord_message:-$DISCORD_MESSAGE}
  echo
}

get_mimir_key() {
  if [ -z "$MIMIR_KEY" ]; then
    read -r -p "=> Enter THORNode Mimir key: " mimir_key
    MIMIR_KEY=${mimir_key}
    echo
  fi
}

get_mimir_value() {
  if [ -z "$MIMIR_VALUE" ]; then
    read -r -p "=> Enter THORNode Mimir value: " mimir_value
    MIMIR_VALUE=${mimir_value}
    echo
  fi
}

get_node_address() {
  [ "$NODE_ADDRESS" != "" ] && unset NODE_ADDRESS
  read -r -p "=> Enter THORNode address to ban: " node_address
  NODE_ADDRESS=${node_address:-$NODE_ADDRESS}
  echo
}

get_txids() {
  if [[ -z ${TXIDS} ]]; then
    echo "=> Enter the TXID(s) to observe (comma separated):"
    read -r TXIDS
  fi
  echo
}

get_node_info() {
  get_node_net
  get_node_type
  get_node_name
}

get_node_info_short() {
  [ "$NAME" = "" ] && get_node_net
  get_node_name
}

get_node_service() {
  [ "$SERVICE" != "" ] && return
  echo "=> Select THORNode service"
  menu thornode thornode bifrost midgard gateway binance-smart-daemon dogecoin-daemon gaia-daemon avalanche-daemon ethereum-daemon bitcoin-daemon litecoin-daemon bitcoin-cash-daemon base-daemon xrp-daemon tron-daemon cardano-daemon zcash-daemon monero-daemon midgard-timescaledb
  SERVICE=$MENU_SELECTED
  echo
}

create_namespace() {
  if ! kubectl get ns "$NAME" >/dev/null 2>&1; then
    echo "=> Creating THORNode Namespace"
    kubectl create ns "$NAME"
    echo
  fi
}

node_exists() {
  kubectl get -n "$NAME" cosmosfullnode/thornode >/dev/null 2>&1
}

snapshot_available() {
  kubectl get crd volumesnapshots.snapshot.storage.k8s.io >/dev/null 2>&1
}

make_snapshot() {
  local pvc
  local service
  local snapshot
  service=$1
  snapshot=$1

  if [[ -n $SNAPSHOT_SUFFIX ]]; then
    snapshot=$snapshot-$SNAPSHOT_SUFFIX
  fi

  if [ "$service" == "midgard" ]; then
    pvc="data-midgard-timescaledb-0"
  else
    pvc=$service
  fi
  if ! kubectl -n "$NAME" get pvc "$pvc" >/dev/null 2>&1; then
    warn "Volume $pvc not found"
    echo
    exit 0
  fi

  echo
  echo "=> Snapshotting service $boldgreen$service$reset of a THORNode named $boldgreen$NAME$reset"
  if [ -z "$TC_NO_CONFIRM" ]; then
    echo -n "$boldyellow:: Are you sure? Confirm [y/n]: $reset" && read -r ans && [ "${ans:-N}" != y ] && return
  fi
  echo

  if kubectl -n "$NAME" get volumesnapshot "$snapshot" >/dev/null 2>&1; then
    echo "Existing snapshot $boldgreen$snapshot$reset exists, ${boldyellow}continuing will overwrite${reset}"
    confirm
    kubectl -n "$NAME" delete volumesnapshot "$snapshot" >/dev/null 2>&1 || true
  fi

  cat <<EOF | kubectl -n "$NAME" apply -f -
    apiVersion: snapshot.storage.k8s.io/v1
    kind: VolumeSnapshot
    metadata:
      name: $snapshot
    spec:
      source:
        persistentVolumeClaimName: $pvc
EOF
  echo
  echo "=> Waiting for $boldgreen$service$reset snapshot $boldyellow$snapshot$reset to be ready to use (can take up to an hour depending on service and provider)"
  until kubectl -n "$NAME" get volumesnapshot "$snapshot" -o yaml | grep "readyToUse: true" >/dev/null 2>&1; do sleep 10; done
  echo "Snapshot $boldyellow$snapshot$reset for $boldgreen$service$reset created"
  echo
}

make_backup() {
  local service
  local spec
  service=$1

  if [ "$service" = "bifrost" ]; then
    CONTAINER="bifrost"
    THORNODEPATH="/root/.thornode"
    KUBENAME=thornode-bifrost
    spec=$(
      cat <<EOF
    {
      "apiVersion": "v1",
      "spec": {
        "containers": [
          {
            "command": [
              "sh",
              "-c",
              "sleep 300"
            ],
            "name": "$CONTAINER",
            "image": "busybox:1.33",
            "volumeMounts": [
              {"mountPath": "/root/.thornode", "name": "data", "subPath": "thornode"},
              {"mountPath": "/var/data/bifrost", "name": "data", "subPath": "data"}
            ]
          }
        ],
        "volumes": [{"name": "data", "persistentVolumeClaim": {"claimName": "$service"}}]
      }
    }
EOF
    )
  else
    CONTAINER="node"
    THORNODEPATH="/home/operator/cosmos/.thornode"
    KUBENAME="thornode"
    spec=$(
      cat <<EOF
    {
      "apiVersion": "v1",
      "spec": {
        "containers": [
          {
            "command": [
              "sh",
              "-c",
              "sleep 300"
            ],
            "name": "$CONTAINER",
            "image": "busybox:1.33",
            "volumeMounts": [{"mountPath": "/home/operator/cosmos", "name":"data"}]
          }
        ],
        "volumes": [{"name": "data", "persistentVolumeClaim": {"claimName": "$service"}}]
      }
    }
EOF
    )
  fi

  echo
  echo "=> Backing up service $boldgreen$service$reset from THORNode in $boldgreen$NAME$reset"
  confirm

  local pod
  pod="$service-0"
  if (kubectl get pod -n "$NAME" -l "app.kubernetes.io/name=$KUBENAME" 2>&1 | grep "No resources found") >/dev/null 2>&1; then
    kubectl run -n "$NAME" "backup-$service" --restart=Never --image="busybox:1.33" --overrides="$spec"
    kubectl wait --for=condition=ready pods "backup-$service" -n "$NAME" --timeout=5m >/dev/null 2>&1
    pod="pod/backup-$service"
  fi

  local seconds
  local day
  seconds=$(date +%s)
  day=$(date +%Y-%m-%d)
  mkdir -p "backups/$NAME/$service/$day"
  if [ "$service" = "bifrost" ]; then
    kubectl exec -it -n "$NAME" "$pod" -c "$CONTAINER" -- sh -c "cd $THORNODEPATH && tar cfz \"$service-$seconds.tar.gz\" localstate-*.json"
  else
    kubectl exec -it -n "$NAME" "$pod" -c "$CONTAINER" -- sh -c "cd $THORNODEPATH && tar cfz \"$service-$seconds.tar.gz\" config/"
  fi
  kubectl exec -n "$NAME" "$pod" -c "$CONTAINER" -- sh -c "cd $THORNODEPATH && tar cfz - \"$service-$seconds.tar.gz\"" | tar xfz - -C "$PWD/backups/$NAME/$service/$day"

  if (kubectl get pod -n "$NAME" -l "app.kubernetes.io/name=$KUBENAME" 2>&1 | grep "No resources found") >/dev/null 2>&1; then
    kubectl delete pod --now=true -n "$NAME" "backup-$service"
  fi

  echo "Backup available in path ./backups/$NAME/$service/$day"
}

get_thornode_image() {
  [ -z "$EXTRA_ARGS" ] && die "Cannot determine thornode image"
  # shellcheck disable=SC2086
  (
    set -eo pipefail

    helm template ./thornode-stack $EXTRA_ARGS --set global.mnemonicSecret=thornode-mnemonic | yq -r 'select((.kind == "CosmosFullNode") and (.metadata.name == "thornode")).spec.chain.versions[0].image'
  )
}

generate_mnemonic() {
  image=$(get_thornode_image)
  echo "=> Generating THORNode Mnemonic phrase using image $image"
  kubectl -n "$NAME" run mnemonic --image="$image" --restart=Never --command -- /bin/sh -c 'tail -F /dev/null'
  kubectl wait --for=condition=ready pods mnemonic -n "$NAME" --timeout=5m >/dev/null 2>&1
  mnemonic=$(kubectl exec -n "$NAME" mnemonic -- thornode keys add generate --dry-run --output json | jq -r '.mnemonic')
  [[ $mnemonic == "" ]] || [[ $mnemonic == "null" ]] && die "Mnemonic generation failed. Please try again."
  kubectl -n "$NAME" create secret generic thornode-mnemonic --from-literal=mnemonic="$mnemonic"
  kubectl -n "$NAME" delete pod --now=true mnemonic
  echo
}

create_mnemonic() {
  local mnemonic
  local image
  # Do nothing if mnemonic already exists.
  kubectl -n "${NAME}" get secrets/thornode-mnemonic >/dev/null 2>&1 && return

  echo "=> Setting THORNode Mnemonic phrase"
  read -r -s -p "Enter mnemonic (empty to generate): " mnemonic
  echo

  # generate mnemonic if empty
  if [[ ${mnemonic} == "" ]]; then
    generate_mnemonic
    return
  fi

  # validate mnemonic
  read -r -s -p "Confirm mnemonic: " mnemonicconf
  echo
  [[ ${mnemonic} != "${mnemonicconf}" ]] && die "Mnemonics mismatch"

  kubectl -n "${NAME}" create secret generic thornode-mnemonic --from-literal=mnemonic="${mnemonic}"
}

create_password() {
  local pwd
  local pwdconf
  if ! kubectl get -n "$NAME" secrets/thornode-password >/dev/null 2>&1; then
    echo "=> Creating THORNode Password"
    read -r -s -p "Enter password: " pwd
    echo
    read -r -s -p "Confirm password: " pwdconf
    echo
    [ "$pwd" != "$pwdconf" ] && die "Passwords mismatch"
    kubectl -n "$NAME" create secret generic thornode-password --from-literal=password="$pwd"
    echo
  fi
}

create_xmr_signer_auth() {
  # Bearer token shared by Bifrost and the XMR signer (bifrost.xmrSigner.authSecret).
  # Created once with 32 random bytes; an existing Secret is never replaced.
  kubectl -n "${NAME}" get secrets/xmr-signer-auth >/dev/null 2>&1 && return
  echo "=> Creating XMR signer auth token"
  od -An -N32 -tx1 /dev/urandom | tr -d ' \n' |
    kubectl -n "${NAME}" create secret generic xmr-signer-auth --from-file=bearer=/dev/stdin
}

display_mnemonic() {
  kubectl get -n "$NAME" secrets/thornode-mnemonic --template="{{.data.mnemonic}}" | base64 --decode
  echo
}

display_pods() {
  kubectl get -n "$NAME" pods
}

display_password() {
  kubectl get -n "$NAME" secrets/thornode-password --template="{{.data.password}}" | base64 --decode
}

thornode_exec() {
  kubectl exec -it -n "$NAME" -c node thornode-0 -- "$@"
}

# Run an in-pod transaction script, which signs through broadcast.sh and exits
# 0 only once the transaction is confirmed on-chain (2 = accepted but not yet
# in a block). Pods whose scripts volume predates broadcast.sh still run the
# old scripts, which exit 0 straight after broadcast, so refuse those rather
# than report an unconfirmed transaction as confirmed. TC_CONFIRM_TIMEOUT
# (seconds, default 90) bounds the wait for inclusion.
thornode_tx() {
  # trunk-ignore(shellcheck/SC2310)
  thornode_exec test -x /kube-scripts/broadcast.sh ||
    die "THORNode pod has no /kube-scripts/broadcast.sh (or the exec failed - see above), so its scripts are out of date: run 'make update', or wait a minute if you just did for the scripts volume to refresh"
  thornode_exec env BROADCAST_CONFIRM_TIMEOUT="${TC_CONFIRM_TIMEOUT:-90}" "$@"
}

bifrost_exec() {
  kubectl exec -it -n "$NAME" -c bifrost bifrost-0 -- "$@"
}

display_status() {
  APP=thornode
  POD=thornode
  CONTAINER=node
  if [ "$TYPE" = "validator" ]; then
    APP=thornode-bifrost
    POD=bifrost
    CONTAINER=bifrost
  fi

  local initialized
  initialized=$(kubectl get pod -n "$NAME" -l app.kubernetes.io/name=$APP -o 'jsonpath={..status.conditions[?(@.type=="Initialized")].status}')
  if [ "$initialized" = "True" ]; then
    local output
    output=$(kubectl exec -it -n "$NAME" $POD-0 -c $CONTAINER -- /scripts/node-status.sh | tee /dev/tty)
    NODE_ADDRESS=$(awk '$1 ~ /ADDRESS/ {match($2, /[a-z0-9]+/); print substr($2, RSTART, RLENGTH)}' <<<"$output")

    if grep -E "^STATUS\s+Active" <<<"$output" >/dev/null; then
      echo -e "\n=> Detected ${red}active$reset validator THORNode on $boldgreen$NET$reset named $boldgreen$NAME$reset"

      # prompt for missing mimir votes if mainnet
      if [ "$NET" = "mainnet" ]; then
        echo "=> Checking for missing mimir votes..."

        # all reminder votes the node is missing
        local missing_votes
        missing_votes=$(thornode_exec curl -s http://localhost:1317/thorchain/mimir/nodes_all |
          jq -r "$(curl -s https://gitlab.com/thorchain/devops/node-launcher/-/raw/master/active-mimir-votes.json | jq -c) - [.mimirs[] | select(.signer==\"$NODE_ADDRESS\") | .key] | .[]")

        if [ -n "$missing_votes" ]; then
          echo
          echo "$red=> Please vote for the following unvoted mimir values:$reset"
          echo "$missing_votes"
        fi
      fi
    fi

  else
    echo "THORNode pod is not currently running, status is unavailable"
  fi
  return
}

deploy_genesis() {
  local args
  [[ $NET =~ ^(mainnet|stagenet|chainnet)$ ]] && args="--set global.passwordSecret=thornode-password"
  helm diff upgrade -C 3 --install "$NAME" ./thornode-stack -n "$NAME" \
    $args $EXTRA_ARGS \
    --set global.mnemonicSecret=thornode-mnemonic \
    --set global.net="$NET" \
    --set thornode.type="genesis"
  echo -e "=> Changes for a $boldgreen$TYPE$reset THORNode on $boldgreen$NET$reset named $boldgreen$NAME$reset"
  confirm
  helm upgrade --install "$NAME" ./thornode-stack -n "$NAME" \
    --create-namespace $args $EXTRA_ARGS \
    --set global.mnemonicSecret=thornode-mnemonic \
    --set global.net="$NET" \
    --set thornode.type="genesis"
}

deploy_validator() {
  local args
  [[ $NET =~ ^(mainnet|stagenet|chainnet)$ ]] && args="--set global.passwordSecret=thornode-password"
  helm diff upgrade -C 3 --install "$NAME" ./thornode-stack -n "$NAME" \
    $args $EXTRA_ARGS \
    --set global.mnemonicSecret=thornode-mnemonic \
    --set global.net="$NET" \
    --set thornode.type="validator"
  echo -e "=> Changes for a $boldgreen$TYPE$reset THORNode on $boldgreen$NET$reset named $boldgreen$NAME$reset"
  confirm
  helm upgrade --install "$NAME" ./thornode-stack -n "$NAME" \
    --create-namespace $args $EXTRA_ARGS \
    --set global.mnemonicSecret=thornode-mnemonic \
    --set global.net="$NET" \
    --set thornode.type="validator"
}

deploy_fullnode() {
  helm diff upgrade -C 3 --install "$NAME" ./thornode-stack -n "$NAME" \
    $args $EXTRA_ARGS \
    --set global.mnemonicSecret=thornode-mnemonic \
    --set global.net="$NET" \
    --set midgard.enabled=true,thornode.bifrost.enabled=false \
    --set bitcoin-daemon.enabled=false,bitcoin-cash-daemon.enabled=false \
    --set litecoin-daemon.enabled=false,ethereum-daemon.enabled=false \
    --set dogecoin-daemon.enabled=false,gaia-daemon.enabled=false \
    --set avalanche-daemon.enabled=false,binance-smart-daemon.enabled=false \
    --set xrp-daemon.enabled=false,cardano-daemon.enabled=false \
    --set tron-daemon.enabled=false \
    --set monero-daemon.enabled=false \
    --set thornode.type="fullnode",gateway.validator=false,gateway.midgard=true,gateway.rpc.limited=false,gateway.api=true
  echo -e "=> Changes for a $boldgreen$TYPE$reset THORNode on $boldgreen$NET$reset named $boldgreen$NAME$reset"
  confirm
  helm upgrade --install "$NAME" ./thornode-stack -n "$NAME" \
    --create-namespace $EXTRA_ARGS \
    --set global.mnemonicSecret=thornode-mnemonic \
    --set global.net="$NET" \
    --set midgard.enabled=true,thornode.bifrost.enabled=false \
    --set bitcoin-daemon.enabled=false,bitcoin-cash-daemon.enabled=false \
    --set litecoin-daemon.enabled=false,ethereum-daemon.enabled=false \
    --set dogecoin-daemon.enabled=false,gaia-daemon.enabled=false \
    --set avalanche-daemon.enabled=false,binance-smart-daemon.enabled=false \
    --set xrp-daemon.enabled=false,cardano-daemon.enabled=false \
    --set tron-daemon.enabled=false \
    --set monero-daemon.enabled=false \
    --set thornode.type="fullnode",gateway.validator=false,gateway.midgard=true,gateway.rpc.limited=false,gateway.api=true
}

disable_cosmosfullnode() {
  DEPLOYMENT_NAME=$1
  POD_NAME=$2
  spec=$(
    cat <<EOF
{
  "spec": {
    "instanceOverrides": {
      "${POD_NAME}-0": {
        "disable": "Pod"
      }
    }
  }
}
EOF
  )
  kubectl -n ${NAME} patch cosmosfullnodes "${DEPLOYMENT_NAME}" -p "$spec" --type=merge
}

enable_cosmosfullnode() {
  DEPLOYMENT_NAME=$1
  POD_NAME=$2
  spec=$(
    cat <<EOF
{
  "spec": {
    "instanceOverrides": {
      "${POD_NAME}-0": null
    }
  }
}
EOF
  )
  kubectl -n ${NAME} patch cosmosfullnodes "${DEPLOYMENT_NAME}" -p "$spec" --type=merge
}
