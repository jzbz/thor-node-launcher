#!/usr/bin/env bash

source ./scripts/core.sh

get_node_info

# The network file, then the operator's local values file if any, then any
# values file already passed in EXTRA_ARGS. get_node_info limits NET to the
# three networks.
EXTRA_ARGS="$(values_args "./thornode-stack/${NET}.yaml") ${EXTRA_ARGS}"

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
