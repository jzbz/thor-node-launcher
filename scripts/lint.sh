#!/usr/bin/env bash
set -euo pipefail

# yamllint's PyYAML dependency is also used by these rendered-chart checks.
python3 scripts/test-xmr-signer.py
python3 scripts/test-rbac-and-egress.py
python3 scripts/test-network-policies.py
# external-ip.sh (gateway, thornode, bifrost) against a mock kubectl.
python3 scripts/test-external-ip.py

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

# The keyring password must reach the containers as a tmpfs file mount, never as
# an env var (see thornode/templates/_helpers.tpl). Render the thornode pod spec
# as a validator and as a fullnode and assert the wiring is intact.
check_signer_password() {
  local TYPE="$1"
  local RENDERED FILE_ENVS MOUNTS VOLUMES ENTRYPOINTS WRAPPED
  RENDERED=$(helm template --values thornode-stack/mainnet.yaml \
    --set "global.net=mainnet" \
    --set "global.mnemonicSecret=thornode-mnemonic" \
    --set "global.passwordSecret=thornode-password" \
    --set "thornode.type=$TYPE" \
    --show-only charts/thornode/templates/cosmosfullnode.yaml thornode-stack/)
  if grep -qE '^[[:space:]]*- name: SIGNER_PASSWD$' <<<"$RENDERED"; then
    echo "[ERR] thornode ($TYPE): SIGNER_PASSWD is injected as an env var; it must be the file mount"
    exit 1
  fi
  FILE_ENVS=$(grep -cE '^[[:space:]]*- name: SIGNER_PASSWD_FILE$' <<<"$RENDERED" || true)
  MOUNTS=$(grep -c 'mountPath: /run/secrets/signer-password' <<<"$RENDERED" || true)
  VOLUMES=$(grep -c 'secretName: thornode-password' <<<"$RENDERED" || true)
  ENTRYPOINTS=$(grep -cE '/scripts/(validator|fullnode|bifrost)\.sh' <<<"$RENDERED" || true)
  # every image entrypoint must be preceded by (or share the line with) the wrapper
  WRAPPED=$(awk '/\/scripts\/(validator|fullnode|bifrost)\.sh/ { if ($0 ~ /signer-entrypoint/ || prev ~ /signer-entrypoint/) n++ } { prev = $0 } END { print n + 0 }' <<<"$RENDERED")
  if [[ $FILE_ENVS -lt 1 ]] || [[ $FILE_ENVS -ne $MOUNTS ]] || [[ $VOLUMES -lt 1 ]] || [[ $ENTRYPOINTS -lt 1 ]] || [[ $WRAPPED -ne $ENTRYPOINTS ]]; then
    echo "[ERR] thornode ($TYPE): keyring password wiring is broken (SIGNER_PASSWD_FILE=$FILE_ENVS mounts=$MOUNTS volumes=$VOLUMES entrypoints=$ENTRYPOINTS wrapped=$WRAPPED)"
    exit 1
  fi
}

# Without a password secret (mocknet/development) the plain-text value is
# injected as before: SIGNER_PASSWD as an env var and no file mount. And both
# pods must ship the wrapper their commands point at.
check_signer_password_fallback() {
  local RENDERED WRAPPERS
  RENDERED=$(helm template --values thornode-stack/mainnet.yaml \
    --set "global.net=mainnet" \
    --set "global.mnemonicSecret=thornode-mnemonic" \
    --set "global.passwordSecret=" \
    --show-only charts/thornode/templates/cosmosfullnode.yaml thornode-stack/)
  if ! grep -qE '^[[:space:]]*- name: SIGNER_PASSWD$' <<<"$RENDERED" || grep -q 'signer-password' <<<"$RENDERED"; then
    echo "[ERR] thornode: without a password secret SIGNER_PASSWD must be injected as an env var and no file mounted"
    exit 1
  fi
  WRAPPERS=$(helm template --values thornode-stack/mainnet.yaml \
    --set "global.net=mainnet" \
    --show-only charts/thornode/templates/thornode/configmap.yaml \
    --show-only charts/thornode/templates/bifrost/configmap.yaml thornode-stack/ |
    grep -c '^  signer-entrypoint.sh: |' || true)
  if [[ $WRAPPERS -ne 2 ]]; then
    echo "[ERR] thornode: expected signer-entrypoint.sh in both the thornode and bifrost scripts ConfigMaps, found $WRAPPERS"
    exit 1
  fi
}

for TYPE in validator fullnode; do
  check_signer_password "$TYPE"
done
check_signer_password_fallback

# Parses the rendered CosmosFullNode, failing on any duplicate mapping key (a
# second podTemplate.containers would silently replace the first), and checks
# that each named container in argv[3:] has a digest-pinned image. For
# gaia-daemon the node container must also keep GODEBUG=multipathtcp=0.
read -r -d '' OPERATOR_IMAGE_CHECK <<'PY' || true
import sys, yaml

class UniqueKeyLoader(yaml.SafeLoader):
    def construct_mapping(self, node, deep=False):
        seen = set()
        for key_node, _ in node.value:
            key = self.construct_object(key_node, deep=deep)
            if key in seen:
                raise yaml.constructor.ConstructorError(None, None, f"duplicate key {key!r}", key_node.start_mark)
            seen.add(key)
        return super().construct_mapping(node, deep)

chart, net, names = sys.argv[1], sys.argv[2], sys.argv[3:]
label = f"{chart} ({net})"
try:
    docs = [d for d in yaml.load_all(sys.stdin, Loader=UniqueKeyLoader) if d]
except yaml.YAMLError as e:
    sys.exit(f"[ERR] {label}: rendered CosmosFullNode does not parse: {e}")
pods = [d["spec"]["podTemplate"] for d in docs if d.get("kind") == "CosmosFullNode"]
if len(pods) != 1:
    sys.exit(f"[ERR] {label}: expected one CosmosFullNode, found {len(pods)}")
by_name = {c.get("name"): c for key in ("initContainers", "containers") for c in pods[0].get(key) or []}
errors = [f"operator-injected container {n} is not overridden with a digest-pinned image"
          for n in names if "@sha256:" not in (by_name.get(n) or {}).get("image", "")]
if chart == "gaia-daemon":
    env = {e.get("name"): e.get("value") for e in (by_name.get("node") or {}).get("env") or []}
    if env.get("GODEBUG") != "multipathtcp=0":
        errors.append("node container lost GODEBUG=multipathtcp=0")
for error in errors:
    print(f"[ERR] {label}: {error}")
sys.exit(1 if errors else 0)
PY

# cosmos-operator injects its own helper containers into every CosmosFullNode
# pod and pulls them from a registry path that no longer serves (see
# thornode.cosmosOperatorImage in thornode/templates/_helpers.tpl). The thornode
# and gaia-daemon charts must keep every one of them overridden with a
# digest-pinned image on every network, and the operator tag and digest copied
# into the values files must match the operator chart and its install script.
check_operator_images() {
  local OPERATOR_IMAGE OPERATOR_TAG VALUES PINNED NET CHART NAMES RENDERED
  OPERATOR_IMAGE=$(sed -n 's/^image: //p' cosmos-operator/values.yaml)
  OPERATOR_TAG=${OPERATOR_IMAGE#*:}
  OPERATOR_TAG=${OPERATOR_TAG%@*}
  for VALUES in thornode/values.yaml thornode-stack/values.yaml gaia-daemon/values.yaml; do
    PINNED=$(awk '/^ *cosmosOperator:/ {f=1; next} f && /^ *tag:/ {t=$2} f && /^ *hash:/ {print "ghcr.io/amygdala-labs/cosmos-operator:" t "@sha256:" $2; exit}' "$VALUES")
    if [[ $PINNED != "$OPERATOR_IMAGE" ]]; then
      echo "[ERR] $VALUES: global.images.cosmosOperator renders $PINNED, cosmos-operator/values.yaml has $OPERATOR_IMAGE"
      exit 1
    fi
  done
  if ! grep -q "^COSMOS_OPERATOR_VERSION=${OPERATOR_TAG}$" scripts/install-cosmos-operator.sh; then
    echo "[ERR] scripts/install-cosmos-operator.sh does not pin COSMOS_OPERATOR_VERSION=${OPERATOR_TAG} like cosmos-operator/values.yaml"
    exit 1
  fi
  for NET in mainnet stagenet chainnet; do
    for CHART in thornode gaia-daemon; do
      RENDERED=$(helm template --values thornode-stack/"$NET".yaml \
        --set "global.net=$NET" \
        --show-only "charts/$CHART/templates/cosmosfullnode.yaml" thornode-stack/)
      if grep -q 'strangelove-ventures' <<<"$RENDERED"; then
        echo "[ERR] $CHART ($NET): rendered CosmosFullNode references ghcr.io/strangelove-ventures, which no longer serves pulls"
        exit 1
      fi
      NAMES="clean-init genesis-init addrbook-init config-merge version-check version-check-interval healthcheck"
      [[ $CHART == gaia-daemon ]] && NAMES="$NAMES snapshot-restore"
      # shellcheck disable=SC2086 # NAMES is a word list
      python3 -c "$OPERATOR_IMAGE_CHECK" "$CHART" "$NET" $NAMES <<<"$RENDERED"
    done
  done
}

check_operator_images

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
