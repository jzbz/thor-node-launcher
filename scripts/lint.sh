#!/usr/bin/env bash
set -euo pipefail

# yamllint's PyYAML dependency is also used by these rendered-chart checks.
python3 scripts/test-xmr-signer.py
python3 scripts/test-rbac-and-egress.py

# Private image pull: pullkey unit tests, then pull-tokens.sh and the core.sh hook on mocks.
# pullkey needs Go 1.27 (go.mod); let an older go fetch that toolchain (golang images pin
# GOTOOLCHAIN=local).
(
  export GOTOOLCHAIN=auto
  cd ci/images/pullkey
  go vet ./...
  go test -count=1 ./...
)
./ci/tests/pull-tokens.sh
./scripts/check-pullkey-image.sh

get_image_versions() {
  local CONF="$1"
  local NET="$1"
  (
    pushd thornode-stack/
    helm dependency build --skip-refresh
    popd
  ) &>/dev/null
  # image: lines, and image references under other keys (a thornode version's bifrost
  # container, in thornode.versions[].containers).
  helm template --values thornode-stack/"$CONF".yaml \
    --set "global.net=$NET" \
    --set "midgard.enabled=true" thornode-stack/ |
    grep -E -e '^\s*image:\s*[^\s]+' \
      -e '^\s*[A-Za-z0-9_-]+:\s*"?[a-z0-9.-]+(:[0-9]+)?/[^ ]+[:@]'
}

check_charts() {
  local NET="$1"

  # Check for k8s definitions that aren't using explicit hashes.
  UNCHAINED=$(get_image_versions "$NET" | grep -vE '@sha256:[0-9a-f]{64}' || true)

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

# The node and bifrost containers must never carry a service account token.
# Both ServiceAccounts disable automount, the bifrost pod disables it too, and
# only the containers that call the API mount the token explicitly (see
# thornode.kubeApiAccessVolume in thornode/templates/_helpers.tpl). Checked per
# container on the parsed render (PyYAML comes with yamllint). A token mount is
# any mount of a projected volume with a serviceAccountToken source, wherever it
# is mounted; anything else at the token path must be an empty volume that
# keeps admission from injecting a token.
read -r -d '' TOKEN_MOUNT_CHECK <<'PY' || true
import sys, yaml
EXPECTED = {"thornode": {"ip-init", "version-check", "version-check-interval"}, "bifrost": {"init-external-ip"}}
SHADOWED = {"thornode": {"node"}}
TOKEN = "/var/run/secrets/kubernetes.io/serviceaccount"
found = {"thornode": set(), "bifrost": set()}
errors = []

def containers(spec):
    for key in ("initContainers", "containers"):
        yield from (spec.get(key) or [])

def is_token_volume(volume):
    sources = (volume.get("projected") or {}).get("sources") or []
    return any("serviceAccountToken" in source for source in sources)

for doc in yaml.safe_load_all(sys.stdin):
    spec = (doc or {}).get("spec") or {}
    if (doc or {}).get("kind") != "CosmosFullNode":
        continue
    pods = [("thornode", spec.get("podTemplate") or {})]
    pods += [(pod.get("name", "pod"), pod) for pod in spec.get("additionalVersionedPods") or []]
    for name, pod in pods:
        if name != "thornode" and pod.get("automountServiceAccountToken") is not False:
            errors.append(f"{name}: the pod does not set automountServiceAccountToken: false")
        volumes = {v.get("name"): v for v in pod.get("volumes") or []}
        for c in containers(pod):
            cname = c.get("name", "?")
            shadowed = False
            for m in c.get("volumeMounts") or []:
                volume = volumes.get(m.get("name"), {})
                at_token_path = m.get("mountPath", "").rstrip("/") == TOKEN
                if is_token_volume(volume):
                    found.setdefault(name, set()).add(cname)
                    if not at_token_path or m.get("readOnly") is not True:
                        errors.append(f"{name}/{cname}: token volume {m.get('name')} must be mounted read-only at {TOKEN}")
                elif at_token_path:
                    if "emptyDir" in volume:
                        shadowed = True
                    else:
                        errors.append(f"{name}/{cname}: {m.get('name')} at the token path is neither the projected token nor an empty volume")
            if cname in SHADOWED.get(name, set()) and not shadowed:
                errors.append(f"{name}/{cname}: no empty volume at the token path")
if found != EXPECTED:
    errors.append("the service account token is mounted in " + str({k: sorted(v) for k, v in found.items()}) + ", expected " + str({k: sorted(v) for k, v in EXPECTED.items()}))
for error in errors:
    print("[ERR] thornode: " + error)
sys.exit(1 if errors else 0)
PY

check_service_account_token() {
  local RENDERED AUTOMOUNT
  RENDERED=$(helm template --values thornode-stack/mainnet.yaml \
    --set "global.net=mainnet" \
    --show-only charts/thornode/templates/thornode/serviceaccount.yaml \
    --show-only charts/thornode/templates/bifrost/serviceaccount.yaml thornode-stack/)
  AUTOMOUNT=$(grep -c '^automountServiceAccountToken: false$' <<<"$RENDERED" || true)
  if [[ $AUTOMOUNT -ne 2 ]]; then
    echo "[ERR] thornode: expected both ServiceAccounts to set automountServiceAccountToken: false, found $AUTOMOUNT"
    exit 1
  fi
  helm template --values thornode-stack/mainnet.yaml \
    --set "global.net=mainnet" \
    --show-only charts/thornode/templates/cosmosfullnode.yaml thornode-stack/ |
    python3 -c "$TOKEN_MOUNT_CHECK"
  # Again with the XMR signer, whose containers mount empty volumes at the token path.
  helm template --values thornode-stack/mainnet.yaml \
    --set "global.net=mainnet" \
    --set "thornode.bifrost.xmrSigner.enabled=true" \
    --set-string "thornode.bifrost.xmrSigner.image.tag=lint" \
    --set-string "thornode.bifrost.xmrSigner.image.digest=sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" \
    --set-string "thornode.bifrost.xmrSigner.image.revision=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" \
    --set-string "thornode.bifrost.xmrSigner.authSecret=xmr-signer-auth" \
    --set-string "global.mnemonicSecret=node-mnemonic" \
    --set-string "thornode.signer.keyringInitImage=registry.gitlab.com/thorchain/thornode:lint@sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc" \
    --show-only charts/thornode/templates/cosmosfullnode.yaml thornode-stack/ |
    python3 -c "$TOKEN_MOUNT_CHECK"
}

check_service_account_token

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
