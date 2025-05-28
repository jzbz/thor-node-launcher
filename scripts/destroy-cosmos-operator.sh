#!/usr/bin/env bash

set -e

source ./scripts/core.sh

echo "=> Deleting Cosmos Operator Stack"

if helm -n cosmos-operator-system status cosmos-operator >/dev/null 2>&1; then
  helm delete cosmos-operator -n cosmos-operator-system
fi

kubectl delete crd cosmosfullnodes.cosmos.strange.love || true
kubectl delete crd scheduledvolumesnapshots.cosmos.strange.love || true
kubectl delete crd statefuljobs.cosmos.strange.love || true

kubectl delete namespace cosmos-operator-system
echo
