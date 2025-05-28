#!/usr/bin/env bash

set -e

source ./scripts/core.sh

get_node_info

if ! node_exists; then
  die "No existing THORNode found, make sure this is the correct name"
fi

source ./scripts/install.sh

echo
echo "=> Waiting for THORNode daemon to be ready"
while [[ $(kubectl get pod -n "$NAME" thornode-0 -o 'jsonpath={..status.conditions[?(@.type=="Ready")].status}' || true) != "True" ]]; do
  sleep 1
done

if [ "$TYPE" != "fullnode" ]; then
  echo
  source ./scripts/set-version.sh
fi
