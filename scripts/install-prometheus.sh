#!/usr/bin/env bash

set -e

source ./scripts/core.sh

PROMETHEUS_VALUES=$(values_args ./prometheus/values.yaml)

if helm -n prometheus-system status prometheus >/dev/null 2>&1; then
  helm diff -C 3 upgrade --install prometheus prometheus-community/kube-prometheus-stack -n prometheus-system $PROMETHEUS_VALUES
  confirm
fi

echo "=> Installing Prometheus/Grafana Stack"
helm upgrade --install prometheus prometheus-community/kube-prometheus-stack -n prometheus-system --create-namespace --wait $PROMETHEUS_VALUES
echo
