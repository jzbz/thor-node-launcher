#!/usr/bin/env bash
set -euo pipefail

# yamllint's PyYAML dependency is also used by these rendered-chart checks.
python3 scripts/test-xmr-signer.py

get_image_versions() {
  local CONF="$1"
  local NET="$1"
  (
    pushd thornode-stack/
    helm dependency build --skip-refresh
    popd
  ) &>/dev/null
  helm template --values thornode-stack/"$CONF".yaml \
    --set "global.net=$NET" \
    --set "midgard.enabled=true" thornode-stack/ |
    grep -E '^\s*image:\s*[^\s]+'
}

check_charts() {
  local NET="$1"

  # Check for k8s definitions that aren't using explicit hashes.
  UNCHAINED=$(get_image_versions "$NET" | grep -v sha256 || true)

  if [ -n "$UNCHAINED" ]; then
    cat <<EOF
[ERR] Some container images are specified without an explicit hash in config $NET:

$UNCHAINED

EOF
    exit 1
  fi
}

command -v kubeconform &>/dev/null || go install github.com/yannh/kubeconform/cmd/kubeconform@v0.6.7

for NET in mainnet stagenet chainnet; do
  check_charts "$NET"
done

./scripts/trunk check --no-fix --upstream origin/master
./scripts/trunk daemon shutdown 2>/dev/null || true

# Lint rendered Helm templates as plain YAML.
RENDER_DIR=$(mktemp -d)
trap 'rm -rf "$RENDER_DIR"' EXIT
helm template thornode-stack --output-dir "$RENDER_DIR" ./thornode-stack
for CHART in cosmos-operator mirroring provider; do
  helm template "$CHART" --output-dir "$RENDER_DIR" "./$CHART"
done
yamllint -c .trunk/configs/.yamllint "$RENDER_DIR"

# Shellcheck the scripts embedded in the thornode scripts configmap, which
# trunk never sees (it skips templates). Default checks only: the repo's
# .shellcheckrc enables every optional check, which the upstream scripts in
# the configmap were never written against.
command -v shellcheck &>/dev/null || {
  echo "[ERR] shellcheck not found on PATH"
  exit 1
}
CM_SCRIPTS="$RENDER_DIR/configmap-scripts"
mkdir "$CM_SCRIPTS"
helm template thornode ./thornode --show-only templates/thornode/configmap.yaml |
  python3 -c '
import os, sys, yaml
for doc in yaml.safe_load_all(sys.stdin):
    for name, body in ((doc or {}).get("data") or {}).items():
        if name.endswith(".sh"):
            with open(os.path.join(sys.argv[1], name), "w") as f:
                f.write(body)
' "$CM_SCRIPTS"
shellcheck --norc "$CM_SCRIPTS"/*.sh

# Lint the Helm charts.
find . -type f -name 'Chart.yaml' -printf '%h\n' |
  while read -r CHART_DIR; do
    pushd "$CHART_DIR"
    printf "Helm lint of %s\n" "$CHART_DIR"
    helm lint .
    printf "Kubeconform of %s\n" "$CHART_DIR"
    # If this triggers an issue for an unknown object type, check if a JSON schema
    # already exists for it in https://github.com/datreeio/CRDs-catalog
    helm template . | kubeconform -skip CosmosFullNode -schema-location default -schema-location https://raw.githubusercontent.com/datreeio/CRDs-catalog/refs/heads/main/monitoring.coreos.com/servicemonitor_v1.json
    popd
  done

# Check thornode-stack with the various net configs.
for NET in mainnet stagenet chainnet; do
  helm lint --values thornode-stack/"$NET".yaml thornode-stack/
done
