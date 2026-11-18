#!/usr/bin/env bash

source ./scripts/core.sh

get_node_info

case $NET in
  mainnet)
    EXTRA_ARGS="-f ./thornode-stack/mainnet.yaml $EXTRA_ARGS"
    ;;
  stagenet)
    EXTRA_ARGS="-f ./thornode-stack/stagenet.yaml $EXTRA_ARGS"
    ;;
  chainnet)
    EXTRA_ARGS="-f ./thornode-stack/chainnet.yaml $EXTRA_ARGS"
    ;;
esac

DEFAULT_STORAGE_CLASS=$(kubectl get storageclass -o=jsonpath='{.items[?(@.metadata.annotations.storageclass\.kubernetes\.io/is-default-class=="true")].metadata.name}')
EXTRA_ARGS="$EXTRA_ARGS --set thornode.persistence.storageClassDefault=$DEFAULT_STORAGE_CLASS"

if node_exists; then
  warn "Found an existing THORNode, make sure this is the node you want to update"
  display_status
  echo
fi

echo -e "=> Deploying a $boldgreen$TYPE$reset THORNode on $boldgreen$NET$reset named $boldgreen$NAME$reset"
confirm

create_namespace
if [ "$TYPE" != "daemons" ]; then
  create_password
  create_mnemonic
  if [[ $TYPE != "fullnode" ]]; then
    create_xmr_signer_auth
  fi
fi
