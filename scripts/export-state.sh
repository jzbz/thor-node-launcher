#!/usr/bin/env bash

source ./scripts/core.sh

get_node_info_short

node_exists || die "No existing THORNode found, make sure this is the correct name"

echo "=> Exporting THORNode chain state from $boldgreen$NAME$reset"
confirm

DATE=$(date +%s)
POD_SPEC=$(kubectl -n "$NAME" get pod thornode-0 -o json | jq .spec)
IMAGE=$(jq -r '.containers[0].image' <<<"$POD_SPEC")
[[ -n $IMAGE && $IMAGE != null ]] || die "Cannot read the image thornode-0 runs: is the node running?"
SPEC=$(
  cat <<EOF
{
  "apiVersion": "v1",
  "spec": {
    "containers": [
      {
        "command": [
          "sh",
          "-c",
          "printf '\n\n' | thornode export --height 2943995"
        ],
        "name": "export-state",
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
SPEC=$(with_pull_secrets "$SPEC" "$POD_SPEC")

disable_cosmosfullnode thornode thornode
kubectl wait --for=delete pods -l app.kubernetes.io/name=thornode -n "${NAME}" --timeout=5m >/dev/null 2>&1 || true
kubectl run -n "$NAME" -it --quiet export-state --restart=Never --image="$IMAGE" --overrides="$SPEC" >"genesis.$DATE.json"
kubectl -n "$NAME" delete pod export-state --wait=false
enable_cosmosfullnode thornode thornode
