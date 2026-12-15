#!/usr/bin/env bash

set -eo pipefail

source ./scripts/core.sh

get_node_info

if ! node_exists; then
  die "No existing THORNode found, make sure this is the correct name"
fi

if [ "$TYPE" != "validator" ]; then
  die "Only validators should be recycled"
fi

display_status

echo -e "=> Recycling a $boldgreen$TYPE$reset THORNode on $boldgreen$NET$reset named $boldgreen$NAME$reset"
echo
echo
warn "!!! Make sure your got your BOND back before recycling your THORNode !!!"
confirm

# Optional resources use --ignore-not-found: with set -e, one missing resource
# would stop the recycle after the keys are gone and before the reinstall.

# delete gateway resources
echo -e "$beige=> Recycling THORNode - deleting gateway resources...$reset"
kubectl -n "$NAME" delete deployment gateway --ignore-not-found
kubectl -n "$NAME" delete service gateway --ignore-not-found
kubectl -n "$NAME" delete configmap gateway-external-ip --ignore-not-found

# delete thornode resources
echo -e "$beige=> Recycling THORNode - deleting thornode resources...$reset"
kubectl -n "$NAME" delete cosmosfullnode thornode
kubectl -n "$NAME" delete configmap thornode-external-ip --ignore-not-found
kubectl -n "$NAME" delete secret thornode-password --ignore-not-found
kubectl -n "$NAME" delete secret thornode-mnemonic --ignore-not-found

# delete all key material from thornode while preserving chain data
echo -e "$beige=> Recycling THORNode - deleting thornode derived keys...$reset"
IMAGE=alpine:latest@sha256:4edbd2beb5f78b1014028f4fbb99f3237d9561100b6881aabbf5acce2c4f9454
SPEC=$(
  cat <<EOF
{
  "apiVersion": "v1",
  "spec": {
    "containers": [
      {
        "command": [
          "rm",
          "-rf",
          "/root/.thornode/THORChain-ED25519",
          "/root/.thornode/data/priv_validator_state.json",
          "/root/.thornode/keyring-file/",
          "/root/.thornode/config/node_key.json",
          "/root/.thornode/config/priv_validator_key.json",
          "/root/.thornode/config/genesis.json"
        ],
        "name": "reset-thornode-keys",
        "stdin": true,
        "tty": true,
        "image": "$IMAGE",
        "volumeMounts": [{"mountPath": "/root", "name":"data"}]
      }
    ],
    "volumes": [{"name": "data", "persistentVolumeClaim": {"claimName": "thornode"}}]
  }
}
EOF
)
kubectl -n "$NAME" run -it --rm reset-thornode-keys --restart=Never --image="$IMAGE" --overrides="$SPEC"

# delete bifrost resources
echo -e "$beige=> Recycling THORNode - deleting bifrost resources...$reset"
# Bifrost now runs in the CosmosFullNode deleted above; older installs had a
# Deployment.
kubectl -n "$NAME" delete deployment bifrost --ignore-not-found
kubectl -n "$NAME" delete pvc bifrost --ignore-not-found
# The XMR signer's state and token belong to the old identity, like Bifrost's
# keyshares: the new mnemonic must not start on them. Helm keeps the PVC, so
# delete it here.
kubectl -n "$NAME" delete pvc bifrost-xmr-signer --ignore-not-found
kubectl -n "$NAME" delete secret xmr-signer-auth --ignore-not-found
kubectl -n "$NAME" delete configmap bifrost-external-ip --ignore-not-found

# recreate resources
echo -e "$green=> Recycling THORNode - recreating deleted resources...$reset"
NET=$NET TYPE=$TYPE NAME=$NAME ./scripts/install.sh

echo -e "$green=> Recycle complete.$reset"
