#!/usr/bin/env bash

source ./scripts/core.sh

get_node_info_short
get_node_service

# bifrost runs as a cosmos-operator additionalVersionedPod whose
# app.kubernetes.io/name label is "thornode-bifrost", so match on app-name
if [[ $SERVICE == "bifrost" ]]; then
  kubectl delete -n "$NAME" pod -l app-name="$SERVICE"
else
  kubectl delete -n "$NAME" pod -l app.kubernetes.io/name="$SERVICE"
fi
