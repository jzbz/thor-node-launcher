#!/usr/bin/env bash

source ./scripts/core.sh

# Upgrade cosmos-operator version here, in cosmos-operator/values.yaml, and in
# global.images.cosmosOperator of thornode/values.yaml and thornode-stack/values.yaml.
COSMOS_OPERATOR_VERSION=v0.25.0-rc10
COSMOS_OPERATOR_COMMIT_SHA="5f01b1dec1d2f9b7976e0fae05feea02ab05ec22"

# Min kube version v1.23.0
KUBE_MIN_VERSION=1.23.0

version() { echo "$@" | awk -F. '{ printf("%d%03d%03d%03d\n", $1,$2,$3,$4); }'; }

KUBE_VERSION=$(kubectl version --output=json)
CLUSTER_KUBE_VERSION=$(echo "$KUBE_VERSION" | jq -r '.serverVersion.gitVersion' | sed -e s/v//)
CLIENT_KUBE_VERSION=$(echo "$KUBE_VERSION" | jq -r '.clientVersion.gitVersion' | sed -e s/v//)

KUBE_MIN_VERSION_NUM=$(version "$KUBE_MIN_VERSION")
CLUSTER_KUBE_VERSION_NUM=$(version "$CLUSTER_KUBE_VERSION")
CLIENT_KUBE_VERSION_NUM=$(version "$CLIENT_KUBE_VERSION")

if [[ $CLUSTER_KUBE_VERSION_NUM -lt $KUBE_MIN_VERSION_NUM ]]; then
  echo "=> Kubernetes version $CLUSTER_KUBE_VERSION is not supported, must be >= $KUBE_MIN_VERSION"
  exit 1
fi

if [[ $CLIENT_KUBE_VERSION_NUM -lt $KUBE_MIN_VERSION_NUM ]]; then
  echo "=> kubectl version $CLIENT_KUBE_VERSION is not supported, must be >= $KUBE_MIN_VERSION"
  exit 1
fi

echo "=> Installing/updating cosmos-operator CRDS..."
git clone -b "$COSMOS_OPERATOR_VERSION" --single-branch https://github.com/amygdala-labs/cosmos-operator.git co
cd co

COMMIT=$(git rev-parse HEAD)
if [[ $COMMIT != "$COSMOS_OPERATOR_COMMIT_SHA" ]]; then
  echo "=> cosmos-operator commit $COMMIT is not $COSMOS_OPERATOR_COMMIT_SHA"
  exit 1
fi

make install
cd ..
rm -rf co

echo "=> Installing/updating Cosmos Operator helm chart"
helm upgrade cosmos-operator cosmos-operator/ --install -n cosmos-operator-system --create-namespace -f ./cosmos-operator/values.yaml

echo Waiting for services to be ready...
kubectl wait --for=condition=Ready --all pods -n cosmos-operator-system --timeout=5m
echo
