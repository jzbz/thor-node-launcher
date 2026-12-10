{{/* vim: set filetype=mustache: */}}
{{/*
Expand the name of the chart.
*/}}
{{- define "thornode.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
Create a default fully qualified app name.
We truncate at 63 chars because some Kubernetes name fields are limited to this (by the DNS naming spec).
If release name contains chart name it will be used as a full name.
*/}}
{{- define "thornode.fullname" -}}
{{- if .Values.fullnameOverride -}}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- $name := default .Chart.Name .Values.nameOverride -}}
{{- if contains $name .Release.Name -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
Create chart name and version as used by the chart label.
*/}}
{{- define "thornode.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
Common labels
*/}}
{{- define "thornode.labels" -}}
helm.sh/chart: {{ include "thornode.chart" . }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/net: {{ include "thornode.net" . }}
app.kubernetes.io/type: {{ .Values.type }}
{{- end -}}

{{/*
Selector labels
*/}}
{{- define "thornode.selectorLabels" -}}
app-name: {{ include "thornode.name" . }}
thornode-name: {{ .Release.Name }}
{{- end -}}

{{/*
Autoupdate CronJob pod labels. No app-name, so thornode Service and
NetworkPolicy selectors never pick up the Job pods.
*/}}
{{- define "thornode.autoupdateSelectorLabels" -}}
app.kubernetes.io/component: autoupdate
thornode-name: {{ .Release.Name }}
{{- end -}}

{{/*
Create the name of the service account to use
*/}}
{{- define "thornode.serviceAccountName" -}}
{{- if .Values.serviceAccount.create -}}
    {{ default (include "thornode.fullname" .) .Values.serviceAccount.name }}
{{- else -}}
    {{ default "default" .Values.serviceAccount.name }}
{{- end -}}
{{- end -}}

{{/*
Net
*/}}
{{- define "thornode.net" -}}
{{- default .Values.net .Values.global.net -}}
{{- end -}}

{{/*
Root required for some containers
TODO: Remove this over time
*/}}
{{- define "thornode.rootSecurityContext" -}}
securityContext:
  runAsNonRoot: false
  runAsUser: 0
  runAsGroup: 0
{{- end -}}

{{/*
Version check ENV for cosmos operator
*/}}
{{- define "thornode.versionCheckEnv" -}}
env:
  - name: DATA_DIR
    value: /home/operator/cosmos/.thornode/data
{{- end -}}

{{/*
Busybox image
*/}}
{{- define "thornode.canonicalBusybox" -}}
image: busybox:{{ .Values.global.images.busybox.tag }}@sha256:{{ .Values.global.images.busybox.hash }}
{{- end -}}

{{/*
Service account token for the containers that talk to the API server.

The chart's ServiceAccounts set automountServiceAccountToken: false, so no
container receives a token unless it mounts this volume. The node and bifrost
containers face the internet and never call the API; external-ip.sh (ip-init,
init-external-ip) and the operator's versioncheck (version-check,
version-check-interval) do. This is the same projected volume the kubelet
would mount automatically, at the same path, so kubectl and client-go find it
without configuration. The Roles grant only what those scripts use.
*/}}
{{- define "thornode.kubeApiAccessVolume" -}}
- name: kube-api-access
  projected:
    defaultMode: 0644
    sources:
      - serviceAccountToken:
          path: token
          expirationSeconds: 3607
      - configMap:
          name: kube-root-ca.crt
          items:
            - key: ca.crt
              path: ca.crt
      - downwardAPI:
          items:
            - path: namespace
              fieldRef:
                apiVersion: v1
                fieldPath: metadata.namespace
{{- end -}}

{{- define "thornode.kubeApiAccessMount" -}}
- name: kube-api-access
  mountPath: /var/run/secrets/kubernetes.io/serviceaccount
  readOnly: true
{{- end -}}

{{/*
A read-only empty volume at the token path. ServiceAccount admission does not
inject a token into a container that already mounts something there, so the
node container stays tokenless even under an account that automounts.
Both take a dict: optional "name" (default no-api-token), and for the volume
optional "medium" and "sizeLimit" (default 1Mi).
*/}}
{{- define "thornode.noApiTokenVolume" -}}
- name: {{ .name | default "no-api-token" }}
  emptyDir:
    {{- with .medium }}
    medium: {{ . }}
    {{- end }}
    sizeLimit: {{ .sizeLimit | default "1Mi" }}
{{- end -}}

{{- define "thornode.noApiTokenMount" -}}
- name: {{ .name | default "no-api-token" }}
  mountPath: /var/run/secrets/kubernetes.io/serviceaccount
  readOnly: true
{{- end -}}

{{/*
Role rules for external-ip.sh, shared by the thornode and bifrost Roles. Takes
(dict "root" $ "fullname" <the workload's fullname>). With global.externalIP set
the script never reads or patches a Service, so no Service rule is granted.
*/}}
{{- define "thornode.externalIPRules" -}}
{{- $root := .root -}}
{{- if not $root.Values.global.externalIP }}
# Read the service the pod is reached through and toggle its load balancer
# annotation.
- apiGroups: [""]
  resources: ["services"]
  resourceNames:
    {{- if $root.Values.global.gateway.enabled }}
    - {{ $root.Values.global.gateway.name | quote }}
    {{- else }}
    - {{ .fullname | quote }}
    {{- end }}
  verbs: ["get", "patch"]
{{- end }}
# Record the address in the external-ip ConfigMap.
- apiGroups: [""]
  resources: ["configmaps"]
  resourceNames: [{{ printf "%s-external-ip" .fullname | quote }}]
  verbs: ["get", "patch"]
# create cannot be limited by name; it cannot overwrite an existing ConfigMap.
- apiGroups: [""]
  resources: ["configmaps"]
  verbs: ["create"]
{{- end -}}

{{/*
cosmos-operator image for the containers the operator injects into the thornode
pod (version-check, version-check-interval, healthcheck). The operator binary
hardcodes ghcr.io/strangelove-ventures for them, an org since renamed to
amygdala-labs; the old registry path no longer serves pulls, so a node that has
to pull fresh cannot start. Overriding the image here by name, pinned by digest,
restores fresh pulls and stops a repointed or squatted tag from changing what
runs in the pod. Keep in sync with cosmos-operator/values.yaml.
*/}}
{{- define "thornode.cosmosOperatorImage" -}}
image: ghcr.io/amygdala-labs/cosmos-operator:{{ .Values.global.images.cosmosOperator.tag }}@sha256:{{ .Values.global.images.cosmosOperator.hash }}
{{- end -}}

{{/*
No-op busybox image
*/}}
{{- define "thornode.noopBusybox" -}}
{{ include "thornode.canonicalBusybox" . }}
command: ['echo', 'no-op']
{{- end -}}

{{/*
Image for the keyring-init container: the newest pinned entry of the version
ladder (or an explicit override). The script only needs `thornode keys`,
`thornode ed25519` and jq, so any ladder image works; the newest one is the
one the node will eventually run on, so the keyring is written in its format.
*/}}
{{- define "thornode.keyringInitImage" -}}
{{- $image := default (last .Values.versions).image .Values.signer.keyringInitImage -}}
{{- if not (contains "@sha256:" $image) -}}
{{- fail (printf "keyring-init image must be digest-pinned, it receives the signer seed phrase: %s" $image) -}}
{{- end -}}
{{ $image }}
{{- end -}}

{{/*
A pod's imagePullSecrets: the list from the values, then releasePullSecret (the
pull Secret of a private release, set by node-launcher) unless already listed.
Call with (dict "secrets" <list> "release" .Values.releasePullSecret).
*/}}
{{- define "thornode.imagePullSecrets" -}}
{{- $secrets := .secrets | default list -}}
{{- with .release -}}
{{- $names := list -}}
{{- range $secrets -}}
{{- $names = append $names .name -}}
{{- end -}}
{{- if not (has . $names) -}}
{{- $secrets = append $secrets (dict "name" .) -}}
{{- end -}}
{{- end -}}
{{- with $secrets -}}
{{ toYaml . }}
{{- end -}}
{{- end -}}

{{/*
Script that creates the signer keyring from the mounted seed phrase before the
thornode/bifrost container starts. Shared by both scripts ConfigMaps.

Images older than 3.20.0 only honor the SIGNER_SEED_PHRASE env var, which the
chart no longer sets (the phrase is mounted as a file instead). With neither a
keyring nor the env var present, their create_thor_user generates a brand new
key, so a fresh node walking the version ladder signs with a key that does not
match the thornode-mnemonic secret -- and the operator's backup is useless.
Creating the keyring here, from the file, makes every image on the ladder find
an existing key and skip generation.
*/}}
{{- define "thornode.keyringInitScript" -}}
#!/bin/bash

set -euo pipefail

: "${SIGNER_NAME:?SIGNER_NAME must be set}"
{{ include "thornode.signerPasswdResolve" . }}
: "${SIGNER_PASSWD:?SIGNER_PASSWD must be set (SIGNER_PASSWD_FILE unreadable?)}"
: "${SIGNER_SEED_PHRASE_FILE:?SIGNER_SEED_PHRASE_FILE must be set}"

die() {
  echo "keyring-init: $*" >&2
  exit 1
}

[ -r "$SIGNER_SEED_PHRASE_FILE" ] || die "$SIGNER_SEED_PHRASE_FILE is not readable"
seed=$(tr -s '[:space:]' ' ' <"$SIGNER_SEED_PHRASE_FILE")
seed="${seed#"${seed%%[![:space:]]*}"}"
seed="${seed%"${seed##*[![:space:]]}"}"
[ -n "$seed" ] || die "$SIGNER_SEED_PHRASE_FILE is empty"

# Only available from 3.20.0 on; the dry-run recover below rejects garbage on
# older images anyway. A 24-word phrase with an invalid checksum passes here
# (legacy compatibility) but cannot be recovered by the SDK, see below.
seed_validated=0
if thornode validate-seed-phrase --help >/dev/null 2>&1; then
  if ! out=$(printf '%s' "$seed" | thornode validate-seed-phrase 2>&1); then
    die "seed phrase is not a valid BIP39 mnemonic: $(tail -1 <<<"$out")"
  fi
  seed_validated=1
  # A short or legacy phrase passes with a warning.
  [ -z "$out" ] || echo "keyring-init: $out"
fi

# Address the seed phrase stands for, derived without touching the keyring.
# Keep the error: a legacy phrase accepted above is rejected here.
derive_err=$(mktemp)
expected=$(printf '%s\n' "$seed" | thornode keys add "$SIGNER_NAME" --recover --dry-run --output json 2>"$derive_err" | jq -r '.address' || true)
derive_msg=""
if [ -z "$expected" ] || [ "$expected" = "null" ]; then
  expected=""
  derive_msg="cannot derive an address from the seed phrase: $(tail -1 "$derive_err" 2>/dev/null)"
fi
rm -f "$derive_err"

# Apply signer.seedPhraseMismatch: fail (default) or warn.
policy() {
  echo "keyring-init: $1" >&2
  [ "${SIGNER_SEED_PHRASE_MISMATCH:-fail}" = "warn" ] && return 0
  die "refusing to start: $1 (set signer.seedPhraseMismatch=warn to override)"
}

mismatch() {
  {
    echo "keyring-init: $1"
    echo "keyring-init: The node signs with a key that is not derived from the stored mnemonic,"
    echo "keyring-init: so the mnemonic is NOT a valid backup of this node. If the node has never"
    echo "keyring-init: bonded, delete the keyring-file directories of both thornode and bifrost"
    echo "keyring-init: and restart to recover from the stored mnemonic. Otherwise export the"
    echo "keyring-init: keys before touching anything."
  } >&2
  policy "keyring does not match the seed phrase"
}

# ed25519 pubkey the seed phrase stands for, derived in a throwaway keyring in
# the container's ephemeral filesystem so the real keyring is only read.
expected_ed25519() {
  local tmp
  tmp=$(mktemp -d)
  printf '%s\n%s\n' "$SIGNER_PASSWD" "$SIGNER_PASSWD" | HOME="$tmp" thornode keys add scratch --keyring-backend file >/dev/null 2>&1 || true
  printf '%s\n' "$seed" | HOME="$tmp" thornode ed25519 2>/dev/null || true
  rm -rf "$tmp"
}

if actual=$(echo "$SIGNER_PASSWD" | thornode keys show "$SIGNER_NAME" -a --keyring-backend file 2>/dev/null); then
  if [ -z "$expected" ]; then
    echo "keyring-init: WARNING: $derive_msg" >&2
    echo "keyring-init: existing '$SIGNER_NAME' keyring ($actual) left unverified"
    exit 0
  fi
  if [ "$actual" != "$expected" ]; then
    mismatch "existing '$SIGNER_NAME' keyring address $actual does NOT match the seed phrase address $expected."
    exit 0
  fi
  echo "keyring-init: existing '$SIGNER_NAME' keyring matches the seed phrase ($actual)"
  # The ed25519 entry is created after the secp256k1 one; make sure an
  # earlier interrupted run did not leave it missing, then verify it too.
  if ! ed_actual=$(thornode ed25519 </dev/null 2>/dev/null); then
    echo "keyring-init: adding the missing ed25519 key from the seed phrase"
    ed_actual=$(printf '%s\n' "$seed" | thornode ed25519)
  fi
  ed_expected=$(expected_ed25519)
  if [ -z "$ed_expected" ]; then
    policy "could not derive the ed25519 key from the seed phrase, existing ed25519 key $ed_actual left unverified"
  elif [ "$ed_actual" != "$ed_expected" ]; then
    mismatch "existing ed25519 key $ed_actual does NOT match the seed phrase's $ed_expected."
  fi
  exit 0
fi

if [ -z "$expected" ]; then
  # No keyring and the phrase cannot be recovered. For a phrase thornode itself
  # accepts (legacy checksum) no image can create the keyring from it either;
  # leave the volume alone so the operator can bring the node's keyring-file
  # directory over, which the next start then checks as far as it can.
  # Anything else is fatal.
  [ "$seed_validated" = 1 ] || die "$derive_msg"
  echo "keyring-init: WARNING: $derive_msg" >&2
  echo "keyring-init: WARNING: no keyring created; copy this node's keyring-file directory onto the volume before it bonds" >&2
  exit 0
fi
echo "keyring-init: creating '$SIGNER_NAME' keyring from the seed phrase"
printf '%s\n%s\n%s\n' "$seed" "$SIGNER_PASSWD" "$SIGNER_PASSWD" | thornode keys add "$SIGNER_NAME" --recover --keyring-backend file >/dev/null
printf '%s\n' "$seed" | thornode ed25519 >/dev/null
actual=$(echo "$SIGNER_PASSWD" | thornode keys show "$SIGNER_NAME" -a --keyring-backend file)
[ "$actual" = "$expected" ] || die "created keyring address $actual does not match seed phrase address $expected"
echo "keyring-init: created '$SIGNER_NAME' keyring ($actual)"
{{- end -}}

{{/*
Keyring password handling.

The chart no longer injects SIGNER_PASSWD as a container env var: containerd
writes every env var into the container's OCI config on the worker node's disk,
next to the keyring the password protects. Instead the thornode-password secret
is mounted as a tmpfs file and SIGNER_PASSWD_FILE points at it. The snippet
below reads the file into SIGNER_PASSWD inside the process that needs it.

The image entrypoints (/scripts/validator.sh, /scripts/bifrost.sh, ...) still
require SIGNER_PASSWD in their environment, so the containers start through
signer-entrypoint.sh, a chart-owned wrapper that resolves the password and
execs the image script. This is a stopgap: once the thornode image resolves
SIGNER_PASSWD_FILE itself (as it does for SIGNER_SEED_PHRASE_FILE), drop the
wrapper and point the commands back at the image scripts.

The plain-text signer.password value is kept as the fallback for setups
without a password secret (mocknet/development); it is injected as before.
*/}}
{{- define "thornode.signerPasswdResolve" -}}
if [ -z "${SIGNER_PASSWD:-}" ] && [ -n "${SIGNER_PASSWD_FILE:-}" ] && [ -r "$SIGNER_PASSWD_FILE" ]; then
  SIGNER_PASSWD=$(cat "$SIGNER_PASSWD_FILE")
  export SIGNER_PASSWD
fi
if [ -n "${SIGNER_PASSWD_FILE:-}" ] && [ -z "${SIGNER_PASSWD:-}" ]; then
  echo "SIGNER_PASSWD_FILE is set but $SIGNER_PASSWD_FILE is unreadable or empty" >&2
  exit 1
fi
{{- end -}}

{{- define "thornode.signerEntrypointScript" -}}
#!/bin/sh
# Resolve SIGNER_PASSWD from the tmpfs secret mount, then exec the image
# entrypoint given as arguments. See the keyring password notes in _helpers.tpl.
{{ include "thornode.signerPasswdResolve" . }}
exec "$@"
{{- end -}}

{{- define "thornode.signerPasswdEnv" -}}
{{- if default .Values.signer.passwordSecret .Values.global.passwordSecret -}}
- name: SIGNER_PASSWD_FILE
  value: /run/secrets/signer-password
{{- else -}}
- name: SIGNER_PASSWD
  value: {{ .Values.signer.password }}
{{- end -}}
{{- end -}}

{{- define "thornode.signerPasswdMount" -}}
- name: signer-password
  mountPath: /run/secrets/signer-password
  subPath: signer-password
  readOnly: true
{{- end -}}

{{- define "thornode.signerPasswdVolume" -}}
- name: signer-password
  secret:
    secretName: {{ default .Values.signer.passwordSecret .Values.global.passwordSecret }}
    defaultMode: 0400
    items:
      - key: password
        path: signer-password
{{- end -}}

{{/*
external-ip.sh for the thornode and bifrost init-external-ip containers. The
gateway chart keeps an identical copy in gateway/templates/configmap.yaml;
scripts/test-external-ip.py checks that the three rendered scripts match.
*/}}
{{- define "thornode.externalIpScript" -}}
#!/bin/bash
# ./external-ip.sh <host_network> <service_name> <config_map>
#
# Script to extract external ip from a service:
# If host network returns public ip of the node
# If LoadBalancer returns external IP either directly or from hostname
# If ClusterIP return service IP
# If NodePort requires global.externalIP
#
# A detected IP is applied to the ConfigMap. An empty result (NodePort without
# global.externalIP) never replaces a stored IP: it is written only where the
# ConfigMap or its externalIP key does not exist yet, and the script fails
# rather than blank a non-empty IP. A failed Service lookup also fails.

HOST_NETWORK=$1
SERVICE=$2
CONFIGMAP=$3

# Record an empty externalIP without overwriting anything: create the ConfigMap
# if it is absent, add the key under a resourceVersion precondition if only the
# key is missing, and otherwise leave it alone. A concurrent writer (such as
# another revision's init container during a rollout) makes the create or patch
# fail; re-read and decide again.
record_empty_ip() {
  for _ in 1 2 3; do
    # <resourceVersion>/<externalIP>/<data map>; empty when the ConfigMap is absent.
    if ! state=$(kubectl get configmap "$CONFIGMAP" --ignore-not-found -o jsonpath='{.metadata.resourceVersion}/{.data.externalIP}/{.data}'); then
      echo "external-ip.sh: could not read configmap $CONFIGMAP; not writing it." >&2
      return 1
    fi
    if [ -z "$state" ]; then
      out=$(kubectl create configmap "$CONFIGMAP" --from-literal=externalIP= 2>&1) && return 0
      case "$out" in *AlreadyExists*) continue ;; esac
      echo "external-ip.sh: could not create configmap $CONFIGMAP: $out" >&2
      return 1
    fi
    rv=${state%%/*}
    rest=${state#*/}
    current=${rest%%/*}
    data=${rest#*/}
    if [ -n "$current" ]; then
      echo "external-ip.sh: no IP to advertise for service $SERVICE; refusing to replace externalIP=$current in $CONFIGMAP with an empty IP. Set global.externalIP to the public IP that forwards to its NodePorts." >&2
      return 1
    fi
    case "$data" in *'"externalIP"'*) return 0 ;; esac
    out=$(kubectl patch configmap "$CONFIGMAP" --type=merge -p "{\"metadata\":{\"resourceVersion\":\"$rv\"},\"data\":{\"externalIP\":\"\"}}" 2>&1) && return 0
    case "$out" in *Conflict*) continue ;; esac
    echo "external-ip.sh: could not add externalIP to configmap $CONFIGMAP: $out" >&2
    return 1
  done
  echo "external-ip.sh: configmap $CONFIGMAP kept changing; not writing it." >&2
  return 1
}

{{- if .Values.global.externalIP }}
# Static external IP provided via global.externalIP: use it directly and skip
# detection. Required when the gateway LoadBalancer is disabled (the LoadBalancer
# branch below polls forever otherwise) and for bare-metal / single-node clusters.
external_ip="{{ .Values.global.externalIP }}"
{{- else }}
external_ip=""
if [ "$HOST_NETWORK" = "true" ]; then
  external_ip=$(curl -s https://whatismyip.akamai.com)
else
  if ! type=$(kubectl get svc "$SERVICE" -o jsonpath='{.spec.type}') || [ -z "$type" ]; then
    echo "external-ip.sh: could not read the type of service $SERVICE; not writing $CONFIGMAP." >&2
    exit 1
  fi

  if [ "$type" = "ClusterIP" ]; then
    external_ip=$(kubectl get svc "$SERVICE" -o jsonpath='{.spec.clusterIP}')
  elif [ "$type" = "NodePort" ]; then
    # No detection for NodePort: peers dial the standard ports, not the NodePorts
    # (30000-32767), so a node IP only works behind whatever forwards one to the
    # other, and only the operator knows that IP. (Nodes are cluster-scoped too,
    # so this pod's namespaced Role could not list them anyway.)
    echo "external-ip.sh: service $SERVICE is type NodePort; set global.externalIP to the public IP that forwards to its NodePorts." >&2
  elif [ "$type" = "LoadBalancer" ]; then
    # Hack TODO remove when this is fixed here https://github.com/kubernetes/kubernetes/issues/82595
    kubectl annotate svc "$SERVICE" service.beta.kubernetes.io/aws-load-balancer-cross-zone-load-balancing-enabled=false --overwrite
    sleep 5
    kubectl annotate svc "$SERVICE" service.beta.kubernetes.io/aws-load-balancer-cross-zone-load-balancing-enabled=true --overwrite

    while [ -z "$external_ip" ]; do
      echo "Waiting for load balancer external endpoint..."
      external_ip=$(kubectl get svc "$SERVICE" -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
      if [ -z "$external_ip" ]; then
        hostname=$(kubectl get svc "$SERVICE" -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')
        [ -n "$hostname" ] && external_ip=$(getent ahostsv4 "$hostname" | awk '{print $1}' | sort -u | head -1)
      fi
      [ -z "$external_ip" ] && sleep 10
    done
  fi
fi
{{- end }}

if [ -z "$external_ip" ]; then
  record_empty_ip || exit 1
  echo "external-ip.sh: $CONFIGMAP has an empty externalIP." >&2
  exit 0
fi

kubectl create configmap "$CONFIGMAP" --from-literal=externalIP="$external_ip" --dry-run=client -o yaml | kubectl apply -f -
{{- end -}}

{{/*
RPC Port
*/}}
{{- define "thornode.rpc" -}}
{{- if eq (include "thornode.net" .) "mainnet" -}}
    {{ .Values.service.port.mainnet.rpc}}
{{- else if eq (include "thornode.net" .) "stagenet" -}}
    {{ .Values.service.port.stagenet.rpc}}
{{- else if eq (include "thornode.net" .) "chainnet" -}}
    {{ .Values.service.port.chainnet.rpc}}
{{- else -}}
    {{ .Values.service.port.mainnet.rpc}}
{{- end -}}
{{- end -}}

{{/*
GRPC Port
*/}}
{{- define "thornode.grpc" -}}
{{- if eq (include "thornode.net" .) "mainnet" -}}
    {{ .Values.service.port.mainnet.grpc}}
{{- else if eq (include "thornode.net" .) "stagenet" -}}
    {{ .Values.service.port.stagenet.grpc}}
{{- else if eq (include "thornode.net" .) "chainnet" -}}
    {{ .Values.service.port.chainnet.grpc}}
{{- else -}}
    {{ .Values.service.port.mainnet.grpc}}
{{- end -}}
{{- end -}}

{{/*
Enshrined Bifrost Port
*/}}
{{- define "thornode.ebifrost" -}}
{{- if eq (include "thornode.net" .) "stagenet" -}}
    {{ .Values.service.port.stagenet.ebifrost}}
{{- else if eq (include "thornode.net" .) "chainnet" -}}
    {{ .Values.service.port.chainnet.ebifrost}}
{{- else -}}
    {{ .Values.service.port.mainnet.ebifrost}}
{{- end -}}
{{- end -}}

{{/*
P2P Port
*/}}
{{- define "thornode.p2p" -}}
{{- if eq (include "thornode.net" .) "mainnet" -}}
    {{ .Values.service.port.mainnet.p2p}}
{{- else if eq (include "thornode.net" .) "stagenet" -}}
    {{ .Values.service.port.stagenet.p2p}}
{{- else if eq (include "thornode.net" .) "chainnet" -}}
    {{ .Values.service.port.chainnet.p2p}}
{{- else -}}
    {{ .Values.service.port.mainnet.p2p}}
{{- end -}}
{{- end -}}

{{/*
chain id
*/}}
{{- define "thornode.chainID" -}}
{{- if eq (include "thornode.net" .) "mainnet" -}}
    {{ .Values.chainID.mainnet}}
{{- else if eq (include "thornode.net" .) "stagenet" -}}
    {{ .Values.chainID.stagenet}}
{{- else if eq (include "thornode.net" .) "chainnet" -}}
    {{ .Values.chainID.chainnet}}
{{- else -}}
    {{ .Values.chainID.mainnet}}
{{- end -}}
{{- end -}}

{{/*
BIFROST PARAMS
*/}}

{{- define "bifrost.name" -}}
{{- default "bifrost" .Values.bifrost.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
Create a default fully qualified app name.
We truncate at 63 chars because some Kubernetes name fields are limited to this (by the DNS naming spec).
If release name contains chart name it will be used as a full name.
*/}}
{{- define "bifrost.fullname" -}}
{{- if .Values.bifrost.fullnameOverride -}}
{{- .Values.bifrost.fullnameOverride | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- $name := default "bifrost" .Values.bifrost.nameOverride -}}
{{- if contains $name .Release.Name -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
Create chart name and version as used by the chart label.
*/}}
{{- define "bifrost.chart" -}}
{{- printf "%s-%s" "bifrost" .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
Common labels
*/}}
{{- define "bifrost.labels" -}}
helm.sh/chart: {{ include "bifrost.chart" . }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end -}}

{{/*
Selector labels
*/}}
{{- define "bifrost.selectorLabels" -}}
app-name: {{ include "bifrost.name" . }}
thornode-name: {{ .Release.Name }}
{{- end -}}

{{/*
Create the name of the service account to use
*/}}
{{- define "bifrost.serviceAccountName" -}}
{{- if .Values.bifrost.serviceAccount.create -}}
    {{ default (include "bifrost.fullname" .) .Values.bifrost.serviceAccount.name }}
{{- else -}}
    {{ default "default" .Values.bifrost.serviceAccount.name }}
{{- end -}}
{{- end -}}

{{/*
Net
*/}}
{{- define "bifrost.net" -}}
{{- default .Values.bifrost.net .Values.global.net -}}
{{- end -}}

{{/*
Thor daemon
*/}}
{{- define "bifrost.thorDaemon" -}}
{{- if eq (include "bifrost.net" .) "mainnet" -}}
    {{ .Values.bifrost.thorDaemon.mainnet }}
{{- else if eq (include "bifrost.net" .) "stagenet" -}}
    {{ .Values.bifrost.thorDaemon.stagenet }}
{{- else if eq (include "bifrost.net" .) "chainnet" -}}
    {{ .Values.bifrost.thorDaemon.chainnet }}
{{- else -}}
    {{ .Values.bifrost.thorDaemon.mainnet }}
{{- end -}}
{{- end -}}

{{/*
Thor ebifrost
*/}}
{{- define "bifrost.thorEBifrost" -}}
{{- if eq (include "bifrost.net" .) "stagenet" -}}
    {{ .Values.bifrost.thorEBifrost.stagenet }}
{{- else if eq (include "bifrost.net" .) "chainnet" -}}
    {{ .Values.bifrost.thorEBifrost.chainnet }}
{{- else -}}
    {{ .Values.bifrost.thorEBifrost.mainnet }}
{{- end -}}
{{- end -}}

{{/*
chainID
*/}}
{{- define "bifrost.chainID" -}}
{{- if eq (include "bifrost.net" .) "mainnet" -}}
    {{ .Values.chainID.mainnet }}
{{- else if eq (include "bifrost.net" .) "stagenet" -}}
    {{ .Values.chainID.stagenet }}
{{- else if eq (include "bifrost.net" .) "chainnet" -}}
    {{ .Values.chainID.chainnet }}
{{- else -}}
    {{ .Values.chainID.mainnet }}
{{- end -}}
{{- end -}}
