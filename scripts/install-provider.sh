#!/usr/bin/env bash

set -e

source ./scripts/core.sh

: "${NAMESPACE:=provider}"

# MinIO's root credentials live in the Secret named by minio.auth in
# provider/values.yaml; refuse to deploy a store without them. The jobs put
# them in a URL, so they may hold letters, digits, "-", "_" and "." only.
minio_enabled=$(yq -r '.minio.enabled' ./provider/values.yaml)
if [[ $minio_enabled == "true" ]]; then
  secret_name=$(yq -r '.minio.auth.secretName' ./provider/values.yaml)
  for key in $(yq -r '.minio.auth.userKey, .minio.auth.passwordKey' ./provider/values.yaml); do
    value=$(kubectl -n "${NAMESPACE}" get secret "$secret_name" -o jsonpath="{.data.$key}" 2>/dev/null | base64 -d || true)
    if [[ -z $value ]]; then
      die "Secret '$secret_name' in namespace '${NAMESPACE}' needs the key '$key' (MinIO root credentials); see minio.auth in provider/values.yaml"
    fi
    if [[ $value =~ [^A-Za-z0-9._-] ]]; then
      die "Key '$key' of Secret '$secret_name' may hold letters, digits, '-', '_' and '.' only: the snapshot and blockstore jobs put it in a URL"
    fi
  done
fi

if helm -n "${NAMESPACE}" status provider >/dev/null 2>&1; then
  helm diff -C 3 upgrade --install provider ./provider -n "${NAMESPACE}" -f ./provider/values.yaml
  confirm
fi

echo "=> Installing Provider"
helm upgrade --install provider ./provider -n "${NAMESPACE}" --create-namespace --wait -f ./provider/values.yaml
echo
