#!/usr/bin/env bash

# Once per shell: a script that sources core.sh again (scripts/set-version.sh after the deploy
# of make update) would otherwise reset the EXIT trap to menu.sh's, and drop the cleanup set since.
declare -F menu.cursor_on >/dev/null || source ./scripts/menu.sh

# reset=$(tput sgr0)              # normal text
reset=$'\e[0m'                  # (works better sometimes)
bold=$(tput bold)               # make colors bold/bright
red="$bold$(tput setaf 1)"      # bright red text
green=$(tput setaf 2)           # dim green text
boldgreen="$bold$green"         # bright green text
fawn=$(tput setaf 3)            # dark yellow text
beige="$fawn"                   # dark yellow text
yellow="$bold$fawn"             # bright yellow text
boldyellow="$bold$yellow"       # bright yellow text
darkblue=$(tput setaf 4)        # dim blue text
blue="$bold$darkblue"           # bright blue text
purple=$(tput setaf 5)          # magenta text
magenta="$purple"               # magenta text
pink="$bold$purple"             # bright magenta text
darkcyan=$(tput setaf 6)        # dim cyan text
cyan="$bold$darkcyan"           # bright cyan text
gray=$(tput setaf 7)            # dim white text
darkgray="$bold"$(tput setaf 0) # bold black = dark gray text
white="$bold$gray"              # bright white text

warn() {
  echo >&2 "$boldyellow:: $*$reset"
}

die() {
  echo >&2 "$red:: $*$reset"
  exit 1
}

# ask_yes QUESTION: asks QUESTION, then "Confirm [y/n]", and succeeds only on
# "y". No answer (end of input, e.g. no terminal) is not a yes either: it
# aborts the script rather than let the caller decide on a missing answer.
ask_yes() {
  local ans=''
  echo -n "$boldyellow:: $1 Confirm [y/n]: $reset"
  read -r ans || [[ -n $ans ]] || die "no answer, aborting"
  [[ $ans == y ]]
}

confirm() {
  if [ -z "${TC_NO_CONFIRM-}" ]; then
    # shellcheck disable=SC2310 # ask_yes exits on its own when there is no answer
    ask_yes "Are you sure?" || exit 1
  fi
  echo
}

get_node_net() {
  if [ "$NET" != "" ]; then
    if [[ ! $NET =~ ^(mainnet|stagenet|chainnet)$ ]]; then
      die "Error NET variable=$NET. NET variable should be either 'mainnet', 'stagenet', or 'chainnet'."
    fi
    return
  fi
  echo "=> Select net"
  menu mainnet mainnet stagenet chainnet
  NET=$MENU_SELECTED
  echo
}

get_node_type() {
  [ "$TYPE" != "" ] && return
  echo "=> Select THORNode type"
  menu validator genesis validator fullnode daemons
  TYPE=$MENU_SELECTED
  echo
}

get_node_name() {
  [ "$NAME" != "" ] && return
  case $NET in
    "mainnet")
      NAME=thornode
      ;;
    "stagenet")
      NAME=thornode-stagenet
      ;;
    "chainnet")
      NAME=thornode-chainnet
      ;;
  esac
  read -r -p "=> Enter THORNode name [$NAME]: " name
  NAME=${name:-$NAME}
  echo
}

get_discord_channel() {
  [ "$DISCORD_CHANNEL" != "" ] && unset DISCORD_CHANNEL
  echo "=> Select THORNode relay channel: "
  menu mainnet mainnet devops
  DISCORD_CHANNEL=$MENU_SELECTED
  echo
}

get_discord_message() {
  [ "$DISCORD_MESSAGE" != "" ] && unset DISCORD_MESSAGE
  if [[ -z ${EDITOR} ]]; then
    # If EDITOR is not set, use read command
    read -r -p "=> Enter THORNode relay message: " discord_message
  else
    # If EDITOR is set, use an editor
    TMPFILE=$(mktemp)
    ${EDITOR} "${TMPFILE}"
    discord_message=$(<"${TMPFILE}")
    rm "${TMPFILE}"
  fi
  DISCORD_MESSAGE=${discord_message:-$DISCORD_MESSAGE}
  echo
}

get_mimir_key() {
  if [ -z "$MIMIR_KEY" ]; then
    read -r -p "=> Enter THORNode Mimir key: " mimir_key
    MIMIR_KEY=${mimir_key}
    echo
  fi
}

get_mimir_value() {
  if [ -z "$MIMIR_VALUE" ]; then
    read -r -p "=> Enter THORNode Mimir value: " mimir_value
    MIMIR_VALUE=${mimir_value}
    echo
  fi
}

get_node_address() {
  [ "$NODE_ADDRESS" != "" ] && unset NODE_ADDRESS
  read -r -p "=> Enter THORNode address to ban: " node_address
  NODE_ADDRESS=${node_address:-$NODE_ADDRESS}
  echo
}

get_txids() {
  if [[ -z ${TXIDS} ]]; then
    echo "=> Enter the TXID(s) to observe (comma separated):"
    read -r TXIDS
  fi
  echo
}

get_node_info() {
  get_node_net
  get_node_type
  get_node_name
}

get_node_info_short() {
  [ "$NAME" = "" ] && get_node_net
  get_node_name
}

# Canonical list of scale-able workloads: the scale menu and the 'all' sweep
# in scale_services, so `SERVICE=all` only touches workloads we explicitly
# support — not arbitrary Deployments/StatefulSets that happen to live in the
# namespace.
SERVICES=(thornode bifrost gateway midgard gaia-daemon ethereum-daemon bitcoin-daemon litecoin-daemon bitcoin-cash-daemon dogecoin-daemon avalanche-daemon binance-smart-daemon base-daemon xrp-daemon tron-daemon ton-daemon cardano-daemon zcash-daemon monero-daemon decred-daemon)

# Workload lookups for the scale scripts. Each returns 0 when found, 2 when the
# workload is not deployed and 1 when the lookup itself failed (RBAC,
# connection, timeout or API error), so an unreachable cluster or a denied read
# is never mistaken for an absent service. Results come back in globals
# (KUBE_OUT, WORKLOAD_KIND, RESOLVED_SERVICE), so call these in the current
# shell, never inside $(...).

# kube_lookup ARGS...: `kubectl get ARGS --ignore-not-found` in $NAME, with
# stdout and stderr in KUBE_OUT. Exits non-zero only when the read failed; a
# missing object succeeds with no object in KUBE_OUT.
kube_lookup() {
  KUBE_OUT=$(kubectl -n "$NAME" get "$@" --ignore-not-found 2>&1)
}

# After a failed kube_lookup of KIND: whether kubectl failed only because the
# CosmosFullNode CRD is not installed, which just means none is deployed.
crd_missing() {
  [[ $1 == cosmosfullnode && $KUBE_OUT == *"doesn't have a resource type \"cosmosfullnode\""* ]]
}

# workload_kind SVC: sets WORKLOAD_KIND to the kind backing SVC in $NAME
# (cosmosfullnode, deploy or sts). Quiet when SVC is not deployed.
# shellcheck disable=SC2310 # no set -e here; failures are handled through return codes
workload_kind() {
  local svc=$1 kind line
  WORKLOAD_KIND=
  for kind in cosmosfullnode deploy sts; do
    if ! kube_lookup "$kind" "$svc" -o name; then
      crd_missing "$kind" && continue
      warn "looking up $kind '$svc' in namespace '$NAME' failed: $KUBE_OUT"
      return 1
    fi
    # Match the object line itself; kubectl may add warnings to the output.
    while IFS= read -r line; do
      if [[ $line == */"$svc" ]]; then
        WORKLOAD_KIND=$kind
        return 0
      fi
    done <<<"$KUBE_OUT"
  done
  return 2
}

# bifrost_declared: whether the thornode CosmosFullNode in $NAME declares a
# bifrost pod. A fullnode (bifrost.enabled=false) has the CosmosFullNode but no
# bifrost additionalVersionedPod, so the parent alone does not count. Always
# says why bifrost is absent: "fullnode" and "no thornode" need different fixes.
# shellcheck disable=SC2310 # no set -e here; failures are handled through return codes
bifrost_declared() {
  local line cfn=0
  if ! kube_lookup cosmosfullnode thornode \
    -o jsonpath='{.metadata.name}{"\n"}{range .spec.additionalVersionedPods[*]}{.name}{"\n"}{end}'; then
    if ! crd_missing cosmosfullnode; then
      warn "reading the bifrost pod from cosmosfullnode 'thornode' in namespace '$NAME' failed: $KUBE_OUT"
      return 1
    fi
  fi
  while IFS= read -r line; do
    [[ $line == bifrost ]] && return 0
    [[ $line == thornode ]] && cfn=1
  done <<<"$KUBE_OUT"
  if ((cfn)); then
    warn "bifrost is not deployed in namespace '$NAME' (fullnode deployment?)"
  else
    warn "thornode CosmosFullNode not found in namespace '$NAME', so no bifrost"
  fi
  return 2
}

# lookup_service SVC: sets WORKLOAD_KIND for SVC (bifrost, cosmosfullnode,
# deploy or sts). Quiet when a workload other than bifrost is not deployed.
lookup_service() {
  if [[ $1 == "bifrost" ]]; then
    WORKLOAD_KIND=bifrost
    bifrost_declared
    return
  fi
  workload_kind "$1"
}

# kind_label KIND: how a looked-up kind reads in messages.
kind_label() {
  case $1 in
    bifrost) echo "pod in CosmosFullNode thornode" ;;
    cosmosfullnode) echo "CosmosFullNode" ;;
    deploy) echo "Deployment" ;;
    sts) echo "StatefulSet" ;;
    *) echo "$1" ;;
  esac
}

# resolve_service NAME: sets RESOLVED_SERVICE and WORKLOAD_KIND, trying NAME
# and then NAME-daemon so short aliases like "gaia" resolve to "gaia-daemon".
resolve_service() {
  local s=$1 candidate rc=2
  RESOLVED_SERVICE=$s
  # bifrost and thornode both live inside the thornode CFN; no alias applies.
  if [[ $s == "bifrost" ]] || [[ $s == "thornode" ]]; then
    lookup_service "$s"
    rc=$?
  else
    for candidate in "$s" "${s}-daemon"; do
      workload_kind "$candidate"
      rc=$?
      if ((rc == 0)); then
        RESOLVED_SERVICE=$candidate
        return 0
      fi
      ((rc == 2)) || return "$rc"
    done
  fi
  # bifrost_declared already said why bifrost is absent.
  if ((rc == 2)) && [[ $s != "bifrost" ]]; then
    warn "Service '$s' not found in namespace '$NAME' (no CosmosFullNode, Deployment, or StatefulSet)"
  fi
  return "$rc"
}

# startup_deps SVC: what SVC waits on before it starts. An init container or
# entrypoint loop polls these, so scaling SVC up while one is scaled down
# leaves it hanging while the scale reports success. This mirrors those wait
# loops; keep it in sync with them:
#   midgard/templates/statefulset.yaml          init-database, init-thor
#   thornode/templates/cosmosfullnode.yaml      bifrost init-thorchain
#   base-daemon/templates/_helpers.tpl          BASE_NODE_L1_BEACON (l1Beacon)
# A dependency only counts when its host:port appears literally in the pod
# spec (refers_to), so moving an address into a ConfigMap hides it from here.
startup_deps() {
  case $1 in
    midgard) echo "midgard-timescaledb thornode" ;; # init-database, init-thor
    bifrost) echo "thornode" ;;                     # init-thorchain
    base-daemon) echo "ethereum-daemon" ;;          # consensus waits for the L1 beacon
    *) ;;
  esac
}

# startup_spec SVC KIND: KUBE_OUT = the pod spec SVC starts from.
startup_spec() {
  case $2 in
    deploy | sts) kube_lookup "$2" "$1" -o jsonpath='{.spec.template.spec}' ;;
    bifrost) kube_lookup cosmosfullnode thornode -o jsonpath='{.spec.additionalVersionedPods[?(@.name=="bifrost")]}' ;;
    cosmosfullnode) kube_lookup cosmosfullnode "$1" -o jsonpath='{.spec.podTemplate}' ;;
    *) return 1 ;;
  esac
}

# refers_to DEP TEXT: whether TEXT has a host:port that reaches DEP in $NAME:
# DEP, DEP.$NAME (optionally .svc[.<cluster domain>][.]), or one of DEP's pods
# through its headless service (DEP-<ordinal or $VAR>.DEP[.$NAME...]), the way
# midgard reaches its database. Whole hostnames only: DEP in another namespace
# (DEP.other-ns), another service in a namespace called DEP (DEP-api.DEP) and
# an image tag (thornode:3.x) do not count. TEXT may be JSON: escapes separate
# words, both the \n of a multi-line script and the \u0026 (&), \u003c (<) and
# \u003e (>) that kubectl's jsonpath prints, and ${VAR:-host} reads as host.
refers_to() {
  local dep=$1 text=$2 host pod svc
  local default_re='\$\{[A-Za-z_][A-Za-z0-9_]*:?[-=]([^}]*)\}'
  local pod_re='^([0-9]+|[$].*)$'
  # A host is a whole token: letters, digits, -_. and the ${}() of a variable
  # in a pod name (midgard-timescaledb-$INDEX).
  local re='(^|[^-A-Za-z0-9_.{}()$])([-A-Za-z0-9_.{}()$]+):[0-9]+([^0-9.]|$)'
  text=${text//\\[nrt]/ }
  text=${text//\\u[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]/ }
  while [[ $text =~ $default_re ]]; do
    text=${text/"${BASH_REMATCH[0]}"/"${BASH_REMATCH[1]}"}
  done
  while [[ $text =~ $re ]]; do
    text=${text#*"${BASH_REMATCH[0]}"}
    host=${BASH_REMATCH[2]%.}
    # Whatever the cluster domain (cluster.local or custom), DEP.NS.svc.<domain>
    # reads as DEP.NS.svc.
    if [[ $host == *.svc.* ]]; then
      host=${host%.svc.*}.svc
    fi
    if [[ $host == *.svc ]]; then
      # Fully qualified, so the label before .svc is the namespace.
      [[ $host == *."$NAME".svc ]] || continue
      host=${host%.svc}
    fi
    host=${host%."$NAME"}
    [[ $host == "$dep" ]] && return 0
    pod=${host%%.*}
    svc=${host#*.}
    [[ $svc == "$dep" && $pod == "$dep"-* && ${pod#"$dep"-} =~ $pod_re ]] && return 0
  done
  return 1
}

# workload_state SVC: 0 running, 2 scaled down, 3 not deployed, 1 lookup
# failed. Sets WORKLOAD_KIND.
# shellcheck disable=SC2310 # no set -e here; failures are handled through return codes
workload_state() {
  local svc=$1 rc line
  workload_kind "$svc"
  rc=$?
  ((rc == 2)) && return 3
  ((rc == 0)) || return 1
  if [[ $WORKLOAD_KIND == cosmosfullnode ]]; then
    # The pod is down when its override disables it (Pod or All), which is
    # what scale-up undoes. spec.replicas is chart config, not scale state.
    kube_lookup cosmosfullnode "$svc" -o jsonpath="{.spec.instanceOverrides['$svc-0'].disable}"
  else
    kube_lookup "$WORKLOAD_KIND" "$svc" -o jsonpath='{.spec.replicas}'
  fi || {
    warn "reading the scale of $WORKLOAD_KIND '$svc' in namespace '$NAME' failed: $KUBE_OUT"
    return 1
  }
  while IFS= read -r line; do
    [[ $line == Pod || $line == All ]] && return 2
    [[ $WORKLOAD_KIND != cosmosfullnode && $line == 0 ]] && return 2
  done <<<"$KUBE_OUT"
  return 0
}

# plan_has SVC: whether SVC is in SCALE_PLAN ("svc:kind" entries).
plan_has() {
  local entry
  for entry in "${SCALE_PLAN[@]}"; do
    [[ ${entry%%:*} == "$1" ]] && return 0
  done
  return 1
}

# plan_startup_deps: before a scale-up, check what each service in
# SCALE_PLAN waits on. A dependency that is not itself in SERVICES
# (midgard-timescaledb, used only by midgard) is scaled up with it; one that is
# must already be up or in the plan, otherwise refuse rather than leave the
# service hanging. Only dependencies the service's own spec points at count,
# e.g. a base-daemon with an external L1 does not wait for ethereum-daemon.
# A referenced dependency with no workload here is only warned about: scaling
# cannot fix it, and something else may serve that host.
# Returns 0 ok, 1 lookup failed, 2 refused.
# shellcheck disable=SC2310 # no set -e here; failures are handled through return codes
plan_startup_deps() {
  local entry svc kind deps dep spec rc
  local -a first=() notes=()
  for entry in "${SCALE_PLAN[@]}"; do
    svc=${entry%%:*}
    kind=${entry#*:}
    deps=$(startup_deps "$svc")
    [[ -n $deps ]] || continue
    if ! startup_spec "$svc" "$kind"; then
      warn "reading the pod spec of '$svc' in namespace '$NAME' failed: $KUBE_OUT"
      return 1
    fi
    spec=$KUBE_OUT
    for dep in $deps; do
      refers_to "$dep" "$spec" || continue
      plan_has "$dep" && continue
      workload_state "$dep"
      rc=$?
      if ((rc == 1)); then
        return 1
      elif ((rc == 3)); then
        warn "$svc waits for $dep at startup, but no $dep is deployed in namespace '$NAME'"
        continue
      elif ((rc != 2)); then
        continue
      elif [[ " ${SERVICES[*]} " == *" $dep "* ]]; then
        warn "$svc waits for $dep at startup, and $dep is scaled down: scale it up first (SERVICE=$dep)"
        return 2
      fi
      notes+=("$svc waits for $dep at startup, and $dep is scaled down: scaling it up too")
      first+=("$dep:$WORKLOAD_KIND")
      SCALE_PLAN+=("$dep:$WORKLOAD_KIND")
    done
  done
  # Only now that nothing was refused.
  for entry in "${notes[@]}"; do
    echo "=> $entry"
  done
  # Dependencies go first.
  local -a rest=()
  for entry in "${SCALE_PLAN[@]}"; do
    [[ " ${first[*]} " == *" $entry "* ]] || rest+=("$entry")
  done
  SCALE_PLAN=("${first[@]}" "${rest[@]}")
}

# scale_one down|up SVC KIND: scale one looked-up workload to 0 or 1.
scale_one() {
  local verb=$1 svc=$2 kind=$3 replicas=0 toggle=disable_cosmosfullnode
  if [[ $verb == up ]]; then
    replicas=1
    toggle=enable_cosmosfullnode
  fi
  case $kind in
    bifrost)
      echo "=> Scaling $verb ${boldyellow}bifrost${reset} in ${boldyellow}${NAME}${reset}"
      "$toggle" thornode bifrost
      ;;
    cosmosfullnode)
      echo "=> Scaling $verb CosmosFullNode ${boldyellow}${svc}${reset} in ${boldyellow}${NAME}${reset}"
      "$toggle" "$svc" "$svc"
      ;;
    deploy)
      echo "=> Scaling $verb deployment ${boldyellow}${svc}${reset} in ${boldyellow}${NAME}${reset}"
      kubectl -n "$NAME" scale --replicas="$replicas" "deploy/$svc"
      ;;
    sts)
      echo "=> Scaling $verb statefulset ${boldyellow}${svc}${reset} in ${boldyellow}${NAME}${reset}"
      kubectl -n "$NAME" scale --replicas="$replicas" "sts/$svc"
      ;;
    *)
      warn "unknown workload kind '$kind' for '$svc'"
      return 1
      ;;
  esac
}

# scale_services down|up: `make scale-down` / `make scale-up` for $SERVICE,
# one service or 'all' (every deployed entry of SERVICES).
# shellcheck disable=SC2310 # no set -e here; failures are handled through return codes
scale_services() {
  local verb=$1 svc rc entry label failed=0 all_color=$boldyellow scope
  local -a absent=()
  SCALE_PLAN=()
  [[ $verb == down ]] && all_color=$red
  if [[ -z $SERVICE ]]; then
    echo "=> Select service to scale $verb (or 'all')"
    # midgard-timescaledb is not in SERVICES ('all' leaves it alone), but it
    # can be picked on its own, as `make halt` could before it used scale-down
    menu thornode "${SERVICES[@]}" midgard-timescaledb all
    SERVICE=${MENU_SELECTED-}
    echo
  fi
  [[ -n $SERVICE ]] || die "no service selected"

  if [[ $SERVICE != "all" ]]; then
    resolve_service "$SERVICE"
    rc=$?
    if ((rc == 2)); then
      die "nothing to scale $verb"
    elif ((rc != 0)); then
      die "could not look up '$SERVICE' in namespace '$NAME'; nothing was scaled $verb"
    fi
    SCALE_PLAN=("$RESOLVED_SERVICE:$WORKLOAD_KIND")
  else
    echo "=> Scaling $verb ${all_color}ALL${reset} known services in ${boldyellow}${NAME}${reset}"
    # Look every service up before confirming or touching anything, so a failed
    # read stops the sweep with nothing changed. Not deployed is normal (e.g. a
    # fullnode has no bifrost), so only bifrost says why it is absent; only a
    # failed lookup aborts.
    for svc in "${SERVICES[@]}"; do
      lookup_service "$svc"
      rc=$?
      if ((rc == 0)); then
        SCALE_PLAN+=("$svc:$WORKLOAD_KIND")
      elif ((rc == 2)); then
        absent+=("$svc")
      else
        die "could not look up '$svc' in namespace '$NAME'; nothing was scaled $verb"
      fi
    done
    if ((${#SCALE_PLAN[@]} == 0)); then
      die "no known service is deployed in namespace '$NAME'; nothing to scale $verb"
    fi
    if ((${#absent[@]} > 0)); then
      echo "=> Not deployed, skipped: ${absent[*]}"
    fi
  fi

  if [[ $verb == up ]]; then
    plan_startup_deps
    rc=$?
    if ((rc == 2)); then
      die "nothing was scaled up"
    elif ((rc != 0)); then
      die "could not check what the services wait on; nothing was scaled up"
    fi
  fi

  # The plan goes last, right above the confirm prompt.
  scope="in ${boldyellow}${NAME}${reset}"
  if [[ $SERVICE == "all" && $verb == up ]]; then
    scope+=" (anything not in SERVICES is left alone unless a listed service waits on it)"
  elif [[ $SERVICE == "all" ]]; then
    scope+=" (anything not in SERVICES is left alone)"
  fi
  echo "=> Will scale $verb ${#SCALE_PLAN[@]} workload(s) $scope:"
  for entry in "${SCALE_PLAN[@]}"; do
    label=$(kind_label "${entry#*:}")
    echo "   ${boldyellow}${entry%%:*}${reset} ($label)"
  done
  confirm
  for entry in "${SCALE_PLAN[@]}"; do
    scale_one "$verb" "${entry%%:*}" "${entry#*:}" || failed=$((failed + 1))
  done
  if ((failed > 0)); then
    die "$failed service(s) failed to scale $verb; see the errors above"
  fi
}

get_node_service() {
  [ "$SERVICE" != "" ] && return
  echo "=> Select THORNode service"
  menu thornode thornode bifrost midgard gateway binance-smart-daemon dogecoin-daemon gaia-daemon avalanche-daemon ethereum-daemon bitcoin-daemon litecoin-daemon bitcoin-cash-daemon base-daemon xrp-daemon tron-daemon cardano-daemon zcash-daemon monero-daemon decred-daemon midgard-timescaledb
  SERVICE=$MENU_SELECTED
  echo
}

create_namespace() {
  if ! kubectl get ns "$NAME" >/dev/null 2>&1; then
    echo "=> Creating THORNode Namespace"
    kubectl create ns "$NAME"
    echo
  fi
}

node_exists() {
  kubectl get -n "$NAME" cosmosfullnode/thornode >/dev/null 2>&1
}

# Prints the helm flags for a tracked values file, followed by the operator's
# local values file that goes with it when that file exists:
#   ./loki/values.yaml -> "-f ./loki/values.yaml -f ./loki/values.local.yaml"
# Local values files are gitignored and come after the tracked file, so they
# override it. See "Local values" in README.md.
values_args() {
  local file="${1%.yaml}.local.yaml"
  if [[ -f ${file} ]]; then
    echo "=> Applying local values from ${file}" >&2
    echo "-f $1 -f ${file}"
  else
    echo "-f $1"
  fi
}

snapshot_available() {
  kubectl get crd volumesnapshots.snapshot.storage.k8s.io >/dev/null 2>&1
}

make_snapshot() {
  local pvc
  local service
  local snapshot
  service=$1
  snapshot=$1

  if [[ -n $SNAPSHOT_SUFFIX ]]; then
    snapshot=$snapshot-$SNAPSHOT_SUFFIX
  fi

  if [ "$service" == "midgard" ]; then
    pvc="data-midgard-timescaledb-0"
  else
    pvc=$service
  fi
  if ! kubectl -n "$NAME" get pvc "$pvc" >/dev/null 2>&1; then
    warn "Volume $pvc not found"
    echo
    exit 0
  fi

  echo
  echo "=> Snapshotting service $boldgreen$service$reset of a THORNode named $boldgreen$NAME$reset"
  if [ -z "$TC_NO_CONFIRM" ]; then
    # shellcheck disable=SC2310 # ask_yes exits on its own when there is no answer
    ask_yes "Are you sure?" || return 0
  fi
  echo

  if kubectl -n "$NAME" get volumesnapshot "$snapshot" >/dev/null 2>&1; then
    echo "Existing snapshot $boldgreen$snapshot$reset exists, ${boldyellow}continuing will overwrite${reset}"
    confirm
    kubectl -n "$NAME" delete volumesnapshot "$snapshot" >/dev/null 2>&1 || true
  fi

  cat <<EOF | kubectl -n "$NAME" apply -f -
    apiVersion: snapshot.storage.k8s.io/v1
    kind: VolumeSnapshot
    metadata:
      name: $snapshot
    spec:
      source:
        persistentVolumeClaimName: $pvc
EOF
  echo
  echo "=> Waiting for $boldgreen$service$reset snapshot $boldyellow$snapshot$reset to be ready to use (can take up to an hour depending on service and provider)"
  until kubectl -n "$NAME" get volumesnapshot "$snapshot" -o yaml | grep "readyToUse: true" >/dev/null 2>&1; do sleep 10; done
  echo "Snapshot $boldyellow$snapshot$reset for $boldgreen$service$reset created"
  echo
}

make_backup() {
  local service
  local spec
  service=$1

  if [ "$service" = "bifrost" ]; then
    CONTAINER="bifrost"
    THORNODEPATH="/root/.thornode"
    KUBENAME=thornode-bifrost
    spec=$(
      cat <<EOF
    {
      "apiVersion": "v1",
      "spec": {
        "containers": [
          {
            "command": [
              "sh",
              "-c",
              "sleep 300"
            ],
            "name": "$CONTAINER",
            "image": "busybox:1.33",
            "volumeMounts": [
              {"mountPath": "/root/.thornode", "name": "data", "subPath": "thornode"},
              {"mountPath": "/var/data/bifrost", "name": "data", "subPath": "data"}
            ]
          }
        ],
        "volumes": [{"name": "data", "persistentVolumeClaim": {"claimName": "$service"}}]
      }
    }
EOF
    )
  else
    CONTAINER="node"
    THORNODEPATH="/home/operator/cosmos/.thornode"
    KUBENAME="thornode"
    spec=$(
      cat <<EOF
    {
      "apiVersion": "v1",
      "spec": {
        "containers": [
          {
            "command": [
              "sh",
              "-c",
              "sleep 300"
            ],
            "name": "$CONTAINER",
            "image": "busybox:1.33",
            "volumeMounts": [{"mountPath": "/home/operator/cosmos", "name":"data"}]
          }
        ],
        "volumes": [{"name": "data", "persistentVolumeClaim": {"claimName": "$service"}}]
      }
    }
EOF
    )
  fi

  echo
  echo "=> Backing up service $boldgreen$service$reset from THORNode in $boldgreen$NAME$reset"
  confirm

  local pod
  pod="$service-0"
  if (kubectl get pod -n "$NAME" -l "app.kubernetes.io/name=$KUBENAME" 2>&1 | grep "No resources found") >/dev/null 2>&1; then
    kubectl run -n "$NAME" "backup-$service" --restart=Never --image="busybox:1.33" --overrides="$spec"
    kubectl wait --for=condition=ready pods "backup-$service" -n "$NAME" --timeout=5m >/dev/null 2>&1
    pod="pod/backup-$service"
  fi

  local seconds
  local day
  seconds=$(date +%s)
  day=$(date +%Y-%m-%d)
  mkdir -p "backups/$NAME/$service/$day"
  if [ "$service" = "bifrost" ]; then
    kubectl exec -it -n "$NAME" "$pod" -c "$CONTAINER" -- sh -c "cd $THORNODEPATH && tar cfz \"$service-$seconds.tar.gz\" localstate-*.json"
  else
    kubectl exec -it -n "$NAME" "$pod" -c "$CONTAINER" -- sh -c "cd $THORNODEPATH && tar cfz \"$service-$seconds.tar.gz\" config/"
  fi
  kubectl exec -n "$NAME" "$pod" -c "$CONTAINER" -- sh -c "cd $THORNODEPATH && tar cfz - \"$service-$seconds.tar.gz\"" | tar xfz - -C "$PWD/backups/$NAME/$service/$day"

  if (kubectl get pod -n "$NAME" -l "app.kubernetes.io/name=$KUBENAME" 2>&1 | grep "No resources found") >/dev/null 2>&1; then
    kubectl delete pod --now=true -n "$NAME" "backup-$service"
  fi

  echo "Backup available in path ./backups/$NAME/$service/$day"
}

get_thornode_image() {
  [ -z "$EXTRA_ARGS" ] && die "Cannot determine thornode image"
  # shellcheck disable=SC2086
  (
    set -eo pipefail

    helm template ./thornode-stack $EXTRA_ARGS --set global.mnemonicSecret=thornode-mnemonic | yq -r 'select((.kind == "CosmosFullNode") and (.metadata.name == "thornode")).spec.chain.versions[0].image'
  )
}

generate_mnemonic() {
  image=$(get_thornode_image)
  echo "=> Generating THORNode Mnemonic phrase using image $image"
  kubectl -n "$NAME" run mnemonic --image="$image" --restart=Never --command -- /bin/sh -c 'tail -F /dev/null'
  kubectl wait --for=condition=ready pods mnemonic -n "$NAME" --timeout=5m >/dev/null 2>&1
  mnemonic=$(kubectl exec -n "$NAME" mnemonic -- thornode keys add generate --dry-run --output json | jq -r '.mnemonic')
  [[ $mnemonic == "" ]] || [[ $mnemonic == "null" ]] && die "Mnemonic generation failed. Please try again."
  kubectl -n "$NAME" create secret generic thornode-mnemonic --from-literal=mnemonic="$mnemonic"
  kubectl -n "$NAME" delete pod --now=true mnemonic
  echo
}

create_mnemonic() {
  local mnemonic
  local image
  # Do nothing if mnemonic already exists.
  kubectl -n "${NAME}" get secrets/thornode-mnemonic >/dev/null 2>&1 && return

  echo "=> Setting THORNode Mnemonic phrase"
  read -r -s -p "Enter mnemonic (empty to generate): " mnemonic
  echo

  # generate mnemonic if empty
  if [[ ${mnemonic} == "" ]]; then
    generate_mnemonic
    return
  fi

  # validate mnemonic
  read -r -s -p "Confirm mnemonic: " mnemonicconf
  echo
  [[ ${mnemonic} != "${mnemonicconf}" ]] && die "Mnemonics mismatch"

  kubectl -n "${NAME}" create secret generic thornode-mnemonic --from-literal=mnemonic="${mnemonic}"
}

create_password() {
  local pwd
  local pwdconf
  if ! kubectl get -n "$NAME" secrets/thornode-password >/dev/null 2>&1; then
    echo "=> Creating THORNode Password"
    read -r -s -p "Enter password: " pwd
    echo
    read -r -s -p "Confirm password: " pwdconf
    echo
    [ "$pwd" != "$pwdconf" ] && die "Passwords mismatch"
    kubectl -n "$NAME" create secret generic thornode-password --from-literal=password="$pwd"
    echo
  fi
}

create_xmr_signer_auth() {
  # Bearer token shared by Bifrost and the XMR signer (bifrost.xmrSigner.authSecret).
  # Created once with 32 random bytes; an existing Secret is never replaced.
  kubectl -n "${NAME}" get secrets/xmr-signer-auth >/dev/null 2>&1 && return
  echo "=> Creating XMR signer auth token"
  od -An -N32 -tx1 /dev/urandom | tr -d ' \n' |
    kubectl -n "${NAME}" create secret generic xmr-signer-auth --from-file=bearer=/dev/stdin
}

display_mnemonic() {
  kubectl get -n "$NAME" secrets/thornode-mnemonic --template="{{.data.mnemonic}}" | base64 --decode
  echo
}

display_pods() {
  kubectl get -n "$NAME" pods
}

display_password() {
  kubectl get -n "$NAME" secrets/thornode-password --template="{{.data.password}}" | base64 --decode
}

# Commands run inside the node/bifrost containers expect SIGNER_PASSWD in their
# environment. The chart mounts the password as a tmpfs file instead of an env
# var (see thornode/templates/_helpers.tpl), so resolve it in-process inside
# the container before running the requested command.
# shellcheck disable=SC2016
SIGNER_PASSWD_PRELUDE='if [ -z "$SIGNER_PASSWD" ] && [ -n "$SIGNER_PASSWD_FILE" ] && [ -r "$SIGNER_PASSWD_FILE" ]; then SIGNER_PASSWD=$(cat "$SIGNER_PASSWD_FILE"); export SIGNER_PASSWD; fi; if [ -n "$SIGNER_PASSWD_FILE" ] && [ -z "$SIGNER_PASSWD" ]; then echo "SIGNER_PASSWD_FILE is set but $SIGNER_PASSWD_FILE is unreadable or empty" >&2; exit 1; fi; exec "$@"'

thornode_exec() {
  kubectl exec -it -n "$NAME" -c node thornode-0 -- sh -c "$SIGNER_PASSWD_PRELUDE" sh "$@"
}

# Run an in-pod transaction script, which signs through broadcast.sh and exits
# 0 only once the transaction is confirmed on-chain (2 = accepted but not yet
# in a block). Pods whose scripts volume predates broadcast.sh still run the
# old scripts, which exit 0 straight after broadcast, so refuse those rather
# than report an unconfirmed transaction as confirmed. TC_CONFIRM_TIMEOUT
# (seconds, default 90) bounds the wait for inclusion.
thornode_tx() {
  # trunk-ignore(shellcheck/SC2310)
  thornode_exec test -x /kube-scripts/broadcast.sh ||
    die "THORNode pod has no /kube-scripts/broadcast.sh (or the exec failed - see above), so its scripts are out of date: run 'make update', or wait a minute if you just did for the scripts volume to refresh"
  thornode_exec env BROADCAST_CONFIRM_TIMEOUT="${TC_CONFIRM_TIMEOUT:-90}" "$@"
}

bifrost_exec() {
  kubectl exec -it -n "$NAME" -c bifrost bifrost-0 -- sh -c "$SIGNER_PASSWD_PRELUDE" sh "$@"
}

display_status() {
  pull_private_refs_warning
  APP=thornode
  POD=thornode
  CONTAINER=node
  if [ "$TYPE" = "validator" ]; then
    APP=thornode-bifrost
    POD=bifrost
    CONTAINER=bifrost
  fi

  local initialized
  initialized=$(kubectl get pod -n "$NAME" -l app.kubernetes.io/name=$APP -o 'jsonpath={..status.conditions[?(@.type=="Initialized")].status}')
  if [ "$initialized" = "True" ]; then
    local output
    output=$(kubectl exec -it -n "$NAME" $POD-0 -c $CONTAINER -- sh -c "$SIGNER_PASSWD_PRELUDE" sh /scripts/node-status.sh | tee /dev/tty)
    NODE_ADDRESS=$(awk '$1 ~ /ADDRESS/ {match($2, /[a-z0-9]+/); print substr($2, RSTART, RLENGTH)}' <<<"$output")

    if grep -E "^STATUS\s+Active" <<<"$output" >/dev/null; then
      echo -e "\n=> Detected ${red}active$reset validator THORNode on $boldgreen$NET$reset named $boldgreen$NAME$reset"

      # prompt for missing mimir votes if mainnet
      if [ "$NET" = "mainnet" ]; then
        echo "=> Checking for missing mimir votes..."

        # all reminder votes the node is missing; the vote list comes from
        # master and is passed to jq as data, after checking it is an array
        local missing_votes active_votes
        active_votes=$(curl -fsS https://gitlab.com/thorchain/devops/node-launcher/-/raw/master/active-mimir-votes.json) || active_votes=""
        if jq -e 'type == "array"' <<<"$active_votes" >/dev/null 2>&1; then
          missing_votes=$(thornode_exec curl -s http://localhost:1317/thorchain/mimir/nodes_all |
            jq -r --argjson active "$active_votes" --arg signer "$NODE_ADDRESS" '$active - [.mimirs[] | select(.signer == $signer) | .key] | .[]')
        else
          warn "Could not fetch the active mimir vote list; skipping the vote check"
          missing_votes=""
        fi

        if [ -n "$missing_votes" ]; then
          echo
          echo "$red=> Please vote for the following unvoted mimir values:$reset"
          echo "$missing_votes"
        fi
      fi
    fi

  else
    echo "THORNode pod is not currently running, status is unavailable"
  fi
  return
}

# Private image pull (docs/Private-Image-Pull.md). While a release is only in a private
# registry, pull-tokens/<net>/<release>/ holds one registry token per node, each sealed to the
# node's on-chain secp256k1 key. setup_pull_secret opens this node's token with its mnemonic in
# a short-lived pod running the public pullkey image (pinned by digest, built from
# ci/images/pullkey), applies it as the $PULL_SECRET Secret and points thornode and bifrost at
# it. Without a token for this node, it only makes sure no private image is needed before the
# release is public.
PULLKEY_IMAGE="registry.gitlab.com/thorchain/devops/node-launcher:pullkey-1.0.1@sha256:eb83fec981ae3a5661a9eca742fb45521bfc8e801f97078082fe4ccdbd248045"
PULL_SECRET=thornode-private-pull
# Image repositories (prefixes) that need a pull token: one release-pull project per net.
PRIVATE_IMAGE_REPOS="registry.gitlab.com/thorchain/thornode-release-pull registry.gitlab.com/thorchain/thornode-private"

pullkey_pod_spec() {
  jq -cn --arg pod "$1" --arg image "$PULLKEY_IMAGE" '{
    apiVersion: "v1",
    metadata: {labels: {"app.kubernetes.io/name": "pullkey"}},
    spec: {
      automountServiceAccountToken: false,
      enableServiceLinks: false,
      restartPolicy: "Never",
      activeDeadlineSeconds: 300,
      terminationGracePeriodSeconds: 1,
      securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: "RuntimeDefault"}},
      nodeSelector: {"kubernetes.io/arch": "amd64"},
      containers: [{
        name: $pod,
        image: $image,
        command: ["/pullkey"],
        args: ["wait"],
        securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}},
        resources: {requests: {cpu: "10m", memory: "16Mi"}, limits: {memory: "64Mi"}}
      }]
    }
  }'
}

# The pullkey pod needs no network at all (kubectl exec does not use the pod network). The
# policy stays in the namespace for the next run: it is applied only when missing, replaced
# whole when changed, and kubectl's error is shown when that fails.
pullkey_network_policy() {
  local spec='{"podSelector":{"matchLabels":{"app.kubernetes.io/name":"pullkey"}},"policyTypes":["Ingress","Egress"]}'
  local current err verb=apply
  # Missing, it is read as empty; kubectl shows any other error, and the policy is left as it is.
  current=$(kubectl -n "$NAME" get networkpolicy pullkey-deny-all -o json --ignore-not-found) || return 1
  if [[ -n $current ]]; then
    if jq -e --argjson want "$spec" '.spec | {podSelector, policyTypes} == $want and (.ingress // []) == [] and (.egress // []) == []' \
      <<<"$current" >/dev/null 2>&1; then
      return 0
    fi
    # kubectl apply keeps the fields it did not set itself: an allow rule added with kubectl edit
    # would stay, and apply would say "unchanged".
    verb=replace
  fi
  if err=$(jq -cn --argjson spec "$spec" '{apiVersion: "networking.k8s.io/v1", kind: "NetworkPolicy", metadata: {name: "pullkey-deny-all"}, spec: $spec}' |
    kubectl -n "$NAME" "$verb" -f - 2>&1 >/dev/null); then
    return 0
  fi
  printf '%s\n' "$err" >&2
  return 1
}

pull_image_is_private() {
  local repo
  for repo in $PRIVATE_IMAGE_REPOS; do
    [[ $1 == "$repo"[-:@]* ]] && return 0
  done
  return 1
}

# Reads the rendered version map: PULL_PRIVATE_HEIGHTS lists the heights of entries with a
# private image ("-" for an entry without a height), PULL_ANY_PRIVATE is set when there is
# one, PULL_LAST_PRIVATE when the newest entry is private, and PULL_PUBLIC_IMAGE is the newest
# public image. Returns 1 when the map cannot be read.
pull_version_map() {
  local rendered height image ref refs private
  PULL_LAST_PRIVATE='' PULL_ANY_PRIVATE='' PULL_PRIVATE_HEIGHTS='' PULL_PUBLIC_IMAGE='' PULL_ENTRIES='' PULL_MAP_OTHER_KEYS=''
  # shellcheck disable=SC2310 # its failure is reported
  if ! rendered=$(pull_render_map 2>/dev/null); then
    # helm's error, not the warnings before it
    warn "Could not render the version map: $(pull_render_map 2>&1 >/dev/null |
      awk '/^Error:/ { e = $0 } NF { l = $0 } END { print (e != "" ? e : l) }' || true)"
    return 1
  fi
  # One line per entry: "<height> <image> <container>=<image>..." ("-" for no height), and a
  # line "other-keys" when an entry has keys besides these (helm and awk only: yq is not a
  # requirement). An entry starts with "      - ", and its first key shares that line.
  PULL_ENTRIES=$(printf '%s\n' "$rendered" | awk '
    function flush() { if (img != "") print (h == "" ? "-" : h), img, refs; h = ""; img = ""; refs = "" }
    /^    versions:$/ { v = 1; next }
    v && !/^      / { flush(); v = 0 }
    v && /^      - / { flush() }
    v && /^      [ -] height: / { line = $0; sub(/^ *(- )?height: */, "", line); h = line; next }
    v && /^      [ -] image: / { line = $0; sub(/^ *(- )?image: */, "", line); img = line; next }
    v && /^      [ -] containers:$/ { next }
    v && /^          [A-Za-z0-9_-]+: / { name = $1; sub(/:$/, "", name); refs = refs " " name "=" $2; next }
    v && /^      [ -] [A-Za-z]/ { other = 1 }
    END { if (v) flush(); if (other) print "other-keys" }')
  if [[ $PULL_ENTRIES == *other-keys ]]; then
    PULL_MAP_OTHER_KEYS=1
    PULL_ENTRIES=${PULL_ENTRIES%other-keys}
  fi
  if [[ -z ${PULL_ENTRIES//[[:space:]]/} ]]; then
    warn "Found no version map in the thornode chart"
    return 1
  fi
  while read -r height image refs; do
    [[ -n $height ]] || continue
    private=''
    for ref in $image $(pull_used_refs "$refs"); do
      # shellcheck disable=SC2310 # a yes/no test
      pull_image_is_private "${ref#*=}" && private=1
    done
    # shellcheck disable=SC2310 # a yes/no test
    pull_image_is_private "$image" || PULL_PUBLIC_IMAGE=$image
    PULL_LAST_PRIVATE=$private
    if [[ -n $private ]]; then
      PULL_ANY_PRIVATE=1
      PULL_PRIVATE_HEIGHTS="$PULL_PRIVATE_HEIGHTS $height"
    fi
  done <<<"$PULL_ENTRIES"
  return 0
}

# pull_render_map: the thornode CosmosFullNode, for its version map. The deploy also sets
# global.mnemonicSecret, which the XMR signer's checks need (they run in this template): the
# signer is off here, as it has no part in the version map.
pull_render_map() {
  # shellcheck disable=SC2086
  helm template ./thornode-stack $EXTRA_ARGS --set thornode.bifrost.xmrSigner.enabled=false --set global.net="$NET" \
    --show-only charts/thornode/templates/cosmosfullnode.yaml
}

# The container images of an entry this deployment runs: none for a fullnode (no bifrost).
pull_used_refs() {
  [[ $TYPE == fullnode ]] || printf '%s' "$1"
}

# Without a token, keyring-init must not use a private image either: it runs on every
# (re)start, long before the upgrade height. Point it at the newest public image instead.
pull_keyring_fallback() {
  # shellcheck disable=SC2310 # an unreadable map is handled
  pull_version_map || pull_unreadable_map
  [[ -n $PULL_LAST_PRIVATE && -n $PULL_PUBLIC_IMAGE ]] || return 0
  warn "keyring-init uses $PULL_PUBLIC_IMAGE until the private release is public"
  EXTRA_ARGS="$EXTRA_ARGS --set thornode.signer.keyringInitImage=$PULL_PUBLIC_IMAGE"
}

# Without the rendered version map nothing can be checked: that is fine with no private release
# in sight, and a stop while one is in flight (pull-tokens/, or a private image in the net's map).
pull_unreadable_map() {
  local repo
  [[ ! -d pull-tokens/$NET ]] || die "Could not render the version map while a private release is in flight: fix the error above and run it again"
  for repo in $PRIVATE_IMAGE_REPOS; do
    if grep -qF -- "$repo" "thornode-stack/$NET.yaml" 2>/dev/null; then
      die "Could not render the version map while a private release is in flight: fix the error above and run it again"
    fi
  done
  warn "If the newest version map image is private, set thornode.signer.keyringInitImage to a public one"
}
# A private patch release replaces an image the node runs (or ran) at a height the chain has
# reached, so a node without a token would lose it on the next restart. pull_patch_guard
# compares every private entry at a reached height with the deployed one: a private image that
# replaces a different deployed one is a patch. Entries at heights still ahead (an upgrade) and
# entries deployed unchanged are fine. ALLOW_PATCH_GUARD_BYPASS=1 lets an unrelated update
# through by keeping the deployed entries (and leaving out new ones at reached heights).
pull_patch_guard() {
  local cfn deployed current height image refs ref dep dep_image dep_refs changed restore='' patched='' added=''
  local bypass="ALLOW_PATCH_GUARD_BYPASS=1 updates while keeping the images this node runs"
  [[ -n $PULL_ANY_PRIVATE ]] || return 0
  # Without a height, a patch cannot be told from an upgrade: refuse rather than guess.
  [[ " $PULL_PRIVATE_HEIGHTS " != *" - "* ]] ||
    die "A private version map entry has no height: cannot tell a private patch from an upgrade, so this node without a pull token does not update now"
  # Its stderr stays apart: kubectl can warn there and still succeed.
  cfn=$(kubectl -n "$NAME" get cosmosfullnode thornode -o json --ignore-not-found) ||
    die "Could not read the deployed version map, needed to tell a private patch from an upgrade: try again"
  [[ -n $cfn ]] || return 0 # a new install
  deployed=$(printf '%s\n' "$cfn" | jq -r '.spec.chain.versions[]? |
    "\(.height) \(.image) \((.containers // {}) | to_entries | map("\(.key)=\(.value)") | join(" "))"') ||
    die "Could not read the deployed version map, needed to tell a private patch from an upgrade: try again"
  # The height the node has reached (empty when the operator has not reported one yet).
  current=$(printf '%s\n' "$cfn" | jq -r '[.status.height // {} | .[]] | max // empty' 2>/dev/null || true)
  [[ $current =~ ^[0-9]+$ ]] || current=''
  while read -r height image refs; do
    [[ $height =~ ^[0-9]+$ && " $PULL_PRIVATE_HEIGHTS " == *" $height "* ]] || continue
    dep=$(printf '%s\n' "$deployed" | awk -v h="$height" '$1 == h { print; exit }')
    if [[ -n $current && $height -gt $current ]]; then
      continue # an upgrade still ahead
    fi
    if [[ -z $dep ]]; then
      # A new entry at a height the chain has reached takes over at once. Without a reported
      # height, it cannot be told from an upgrade still ahead: treat it like a reached one.
      restore="$restore$height DROP"$'\n'
      added="$added${added:+, }$height"
      continue
    fi
    read -r _ dep_image dep_refs <<<"$dep"
    changed=''
    # shellcheck disable=SC2310 # a yes/no test
    if pull_image_is_private "$image" && [[ $image != "$dep_image" ]]; then changed=1; fi
    for ref in $(pull_used_refs "$refs"); do
      # shellcheck disable=SC2310 # a yes/no test
      if pull_image_is_private "${ref#*=}" && [[ " $dep_refs " != *" $ref "* ]]; then changed=1; fi
    done
    if [[ -n $changed ]]; then
      restore="$restore$dep"$'\n'
      patched="$patched${patched:+, }$height"
    fi
  done <<<"$PULL_ENTRIES"
  [[ -n $restore ]] || return 0
  if [[ ${ALLOW_PATCH_GUARD_BYPASS-} != 1 ]]; then
    [[ -z $patched ]] ||
      die "The private release replaces the image this node runs at height $patched, and this node has no pull token: do not update now, run make update after the release is public ($bypass)"
    [[ -n $current ]] ||
      die "The private release adds an entry at height $added, and this node has not reported the height it has reached, so that entry cannot be told from an upgrade still ahead: try again once it reports one, or after the release is public (ALLOW_PATCH_GUARD_BYPASS=1 updates without that entry)"
    die "The private release adds an entry at height $added, which this node has already reached, and this node has no pull token: do not update now, run make update after the release is public (ALLOW_PATCH_GUARD_BYPASS=1 updates without that entry)"
  fi
  [[ -z $PULL_MAP_OTHER_KEYS ]] ||
    die "ALLOW_PATCH_GUARD_BYPASS=1 cannot keep the running images: the version map has keys this check does not know"
  pull_keep_deployed_entries "$restore" "$patched" "$added"
}

# pull_trap_command <trap -p output>: the command of that trap, or nothing.
pull_trap_command() {
  [[ -n $1 ]] || return 0
  eval "set -- $1" # trap -- '<command>' EXIT
  printf '%s' "$3"
}

# pull_restore_traps <trap -p INT TERM output>: back to those INT and TERM handlers.
pull_restore_traps() {
  trap - INT TERM
  [[ -z $1 ]] || eval "$1"
}

# pull_keep_deployed_entries <entries> <patched heights> <new heights>: rewrites the version map
# with the deployed entries at the patched heights and without the new ones, as a values file
# added to EXTRA_ARGS, then checks that the render is exactly that: a --set in EXTRA_ARGS would
# win over the file.
pull_keep_deployed_entries() {
  local restore=$1 patched=$2 added=$3 file height image refs ref entry wanted rendered
  # EXTRA_ARGS is split, and globbed, unquoted: the file's path must have nothing either changes.
  local tmp=${TMPDIR:-/tmp}
  [[ $tmp =~ ^[A-Za-z0-9._/-]+$ ]] || tmp=/tmp
  file=$(mktemp "$tmp/node-launcher-versions.XXXXXX")
  # helm reads it in this run's deploy: nothing needs it after the run. An EXIT trap already
  # set (menu.sh restores the cursor in one) still runs first.
  PULL_VERSIONS_FILE=$file
  local exit_trap
  exit_trap=$(trap -p EXIT)
  exit_trap=$(pull_trap_command "$exit_trap")
  # shellcheck disable=SC2064 # the earlier trap's command, expanded now
  trap "${exit_trap:+$exit_trap; }rm -f -- \"\$PULL_VERSIONS_FILE\"" EXIT
  wanted=''
  {
    echo "thornode:"
    echo "  versions:"
    while read -r height image refs; do
      [[ -n $height ]] || continue
      entry=$(printf '%s' "$restore" | awk -v h="$height" '$1 == h { print; exit }')
      [[ $entry != *" DROP" ]] || continue
      [[ -z $entry ]] || read -r height image refs <<<"$entry"
      wanted="$wanted$height $image $refs"$'\n'
      if [[ $height == - ]]; then
        echo "    - image: $image"
      else
        echo "    - height: $height"
        echo "      image: $image"
      fi
      if [[ -n $refs ]]; then
        echo "      containers:"
        for ref in $refs; do
          echo "        ${ref%%=*}: ${ref#*=}"
        done
      fi
    done <<<"$PULL_ENTRIES"
  } >"$file"
  EXTRA_ARGS="$EXTRA_ARGS -f $file"
  # shellcheck disable=SC2310 # an unreadable map is handled
  pull_version_map || die "ALLOW_PATCH_GUARD_BYPASS=1: could not render the kept version map"
  rendered=$(printf '%s' "$PULL_ENTRIES" | awk 'NF { $1 = $1; print }')
  wanted=$(printf '%s' "$wanted" | awk 'NF { $1 = $1; print }')
  [[ $rendered == "$wanted" ]] ||
    die "ALLOW_PATCH_GUARD_BYPASS=1 cannot keep the running images: a --set in EXTRA_ARGS overrides the version map"
  echo >&2
  [[ -z $patched ]] ||
    echo >&2 "$red:: ALLOW_PATCH_GUARD_BYPASS=1: this node keeps the images it runs at height $patched instead of the private patch.$reset"
  [[ -z $added ]] ||
    echo >&2 "$red:: ALLOW_PATCH_GUARD_BYPASS=1: the new private entry at height $added is left out.$reset"
  echo >&2 "$red:: Run make update again once the release is public.$reset"
  echo >&2
}

# Fullnodes never get a token: they wait for the public image.
pull_fullnode_guard() {
  # shellcheck disable=SC2310 # an unreadable map is handled
  if ! pull_version_map; then
    pull_unreadable_map
    return 0
  fi
  [[ -n $PULL_ANY_PRIVATE ]] || return 0
  pull_patch_guard
  pull_no_token_banner ""
}
pull_no_token_banner() {
  echo >&2
  echo >&2 "$red:: This node deploys without a pull token for the private ${1:+$1 }image.$reset"
  echo >&2 "$red:: It will NOT run ${1:-it} at its upgrade height until the image is public and you$reset"
  echo >&2 "$red:: run make update again after that announcement.$reset"
  echo >&2
}

# pull_project: the release-pull project of this node's net, the one scripts/pull-tokens.sh
# issues its tokens for.
pull_project() {
  case $NET in
    stagenet) echo thorchain/thornode-release-pull-stagenet ;;
    chainnet) echo thorchain/thornode-release-pull-chainnet ;;
    *) echo thorchain/thornode-release-pull ;;
  esac
}

# pull_token_live <Secret JSON>: 0 when GitLab grants its token pull access to this net's
# release-pull project, 1 when it is malformed or GitLab refuses it (401: revoked, expired; or no
# pull access), 2 when that cannot be told (no network, a 5xx, a 403 that is not GitLab's own),
# 3, without asking GitLab, when it is for another project (another net's), and 4 when GitLab
# denies it (a 403 DENIED: a token without registry access, or the project shuts this node out). The token goes from jq to curl's config on
# stdin: never an argument, a variable or a file.
pull_token_live() {
  local repo key response status access denied
  repo=$(pull_project)
  # The fields go into curl's config: check them here too, not only in pullkey.
  key=$(printf '%s\n' "$1" | jq -r '.data[".dockerconfigjson"]' | base64 --decode 2>/dev/null |
    jq -r '.auths | to_entries | select(length == 1) | .[0] |
      select((.key | test("^registry\\.gitlab\\.com/thorchain/thornode-release-pull(-[a-z]+)?$")) and
        (.value.username | test("^[A-Za-z0-9+._-]{1,255}$")) and (.value.password | test("^[A-Za-z0-9_.-]{8,255}$"))) |
      .key' 2>/dev/null) || key=''
  [[ -n $key ]] || return 1
  # pullkey accepts any release-pull project: a token of another net's would pass GitLab's check
  # for its own project, but could not pull this net's image.
  [[ $key == "registry.gitlab.com/$repo" ]] || return 3
  response=$(printf '%s\n' "$1" | jq -r '.data[".dockerconfigjson"]' | base64 --decode |
    jq -r --arg repo "$repo" '.auths | to_entries[0] |
      "user = \"\(.value.username):\(.value.password)\"",
      "url = \"https://gitlab.com/jwt/auth?service=container_registry&scope=repository:\($repo):pull\""' |
    curl -s -w '\n%{http_code}' --max-time 10 -K - 2>/dev/null) || response=$'\n000'
  status=${response##*$'\n'}
  response=${response%$'\n'*}
  # Bad credentials are a 401. GitLab answers a 403 DENIED to credentials without registry access
  # (a deploy token without read_registry), and to valid ones the project shuts out (an IP
  # allowlist): such a token is not usable now, but may not be dead either. Any other 403 can
  # come from an IP block or a proxy in the way, so it says nothing about the token.
  case $status in
    200) ;;
    401)
      response=
      return 1
      ;;
    403)
      denied=$(printf '%s' "$response" | jq -r 'any(.errors[]?; .code == "DENIED")' 2>/dev/null) || denied=''
      response=
      [[ $denied != true ]] || return 4
      return 2
      ;;
    *)
      response=
      return 2
      ;;
  esac
  # GitLab answers valid credentials with a registry token that lists what they may do: a token
  # of another project (or one without read_registry) gets no pull access to this one.
  access=$(printf '%s' "$response" | jq -r --arg repo "$repo" '(.token // .access_token) | split(".")[1] |
    gsub("-"; "+") | gsub("_"; "/") | . + ("=" * ((4 - length % 4) % 4)) | @base64d | fromjson |
    if any(.access[]?; .type == "repository" and .name == $repo and ((.actions // []) | index("pull")) != null)
    then "pull" else "none" end' 2>/dev/null) || access=''
  response=
  case $access in
    pull) return 0 ;;
    none) return 1 ;;
    *) return 2 ;;
  esac
}

# The chart adds the release's pull Secret to both pods' imagePullSecrets, after the ones the
# values already list (an index here would replace those).
pull_secret_args() {
  EXTRA_ARGS="$EXTRA_ARGS --set-string thornode.releasePullSecret=$PULL_SECRET"
}

# A pod that a maintenance command (make debug, export-state, hard-reset-thornode) starts with a
# node's image needs the pull Secrets of the pod it stands in for: during a private release, a
# worker that has not cached the image must pull it with the release's pull Secret.
# with_pull_secrets <pod overrides JSON> <spec of the pod it stands in for>
with_pull_secrets() {
  jq -c --argjson src "${2:-null}" '.spec.imagePullSecrets = ($src.imagePullSecrets // [])' <<<"$1"
}

# Opens this node's token and applies the Secret. Returns 1 when this node has no usable
# token, 2 when the token could not be opened (the pod, kubectl exec or the apply failed), and 3
# when the operator declined to open it. On 2 and 3, a Secret this release already has is kept.
pull_secret_apply() {
  local dir=$1 release=${1##*/} hrp=thorpub files pod spec out secret answer rc=0
  case $NET in
    stagenet) hrp=sthorpub ;;
    chainnet) hrp=cthorpub ;;
    *) hrp=thorpub ;;
  esac
  # Regular files only: a symlink could point anywhere on this machine.
  local file
  files=()
  shopt -s nullglob
  for file in "$dir"/*.enc; do
    if [[ -f $file && ! -L $file ]]; then
      files+=("$file")
    else
      warn "Ignoring $file: not a regular file"
    fi
  done
  shopt -u nullglob
  [[ ${#files[@]} -gt 0 ]] || return 1
  if [[ $PULLKEY_IMAGE != *@sha256:* ]]; then
    warn "pull-tokens/$NET/$release exists but this node-launcher has no pinned pullkey image: update node-launcher"
    return 1
  fi
  # Opening reads the mnemonic: ask first, before the deploy's own diff and confirmation,
  # and before anything gets the thornode-mnemonic Secret (even a lookup fetches its data).
  if [[ -z ${TC_NO_CONFIRM-} ]]; then
    read -r -p "=> Open this node's pull token for the private $release image (reads the mnemonic in a short-lived pod)? [y/n]: " answer
    [[ $answer == y ]] || return 3
  fi
  local lookup
  if ! lookup=$(kubectl -n "$NAME" get secret thornode-mnemonic -o name 2>&1); then
    if [[ $lookup == *NotFound* ]]; then
      warn "No thornode-mnemonic secret: cannot open a $release pull token"
      return 1
    fi
    warn "Could not read the thornode-mnemonic secret"
    return 2
  fi

  echo "=> Looking for this node's pull token for the private $release image"
  # The pullkey image is linux/amd64: say so plainly on a cluster without such a node.
  local amd64
  if amd64=$(kubectl get nodes -l kubernetes.io/arch=amd64 -o name 2>/dev/null) && [[ -z $amd64 ]]; then
    warn "This cluster has no amd64 node, and the pullkey image (linux/amd64) cannot run on others"
    return 2
  fi
  # A pod left by an interrupted run, then this run's pod, which only waits: pullkey open runs
  # through kubectl exec, whose output (the token) is not written to the container log.
  kubectl -n "$NAME" delete pod -l app.kubernetes.io/name=pullkey --ignore-not-found --wait=false >/dev/null 2>&1 || true
  pod="pullkey-$(date +%s)-$RANDOM"
  # shellcheck disable=SC2310 # an empty spec is refused below
  spec=$(pullkey_pod_spec "$pod") || spec=
  # shellcheck disable=SC2310 # failing to restrict it is reported, not fatal
  pullkey_network_policy || warn "Could not apply the pullkey-deny-all NetworkPolicy: the pullkey pod may have network access"
  # The caller's INT and TERM handlers come back once the pod is gone.
  local caller_traps
  caller_traps=$(trap -p INT TERM)
  trap 'kubectl -n "$NAME" delete pod "$pod" --ignore-not-found --wait=false >/dev/null 2>&1; exit 130' INT TERM
  if [[ -z $spec ]] ||
    ! kubectl -n "$NAME" run "$pod" --restart=Never --image="$PULLKEY_IMAGE" --overrides="$spec" >/dev/null ||
    ! kubectl -n "$NAME" wait --for=condition=Ready "pod/$pod" --timeout=2m >/dev/null; then
    kubectl -n "$NAME" delete pod "$pod" --ignore-not-found --wait=false >/dev/null 2>&1 || true
    pull_restore_traps "$caller_traps"
    warn "Could not start the pullkey pod"
    return 2
  fi
  # The mnemonic goes from the Secret to pullkey's stdin through pipes only: never an
  # argument, a file or a log line. It goes on one line, since pullkey reads it up to the first
  # newline and the chart accepts one stored over several. pullkey prints a pull Secret, one JSON
  # line, for every usable token sealed to this node.
  if out=$(
    {
      kubectl -n "$NAME" get secret thornode-mnemonic -o jsonpath='{.data.mnemonic}' | base64 --decode | tr '\n' ' '
      echo
      # One line per file, whatever its last byte: a file without a final newline must not
      # run into the next one (pullkey skips empty lines).
      for file in "${files[@]}"; do
        cat -- "$file"
        echo
      done
    } | kubectl -n "$NAME" exec -i "$pod" -- /pullkey open --all --name "$PULL_SECRET" --release "$release" --hrp "$hrp"
  ); then
    rc=0
  else
    rc=$?
  fi
  kubectl -n "$NAME" delete pod "$pod" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  pull_restore_traps "$caller_traps"
  # Anyone can seal to a node's key, so a token is only used once GitLab accepts it: the first
  # live one wins, and an unchecked one only when GitLab could check none of them (no network, a
  # 5xx, a 403 that is not GitLab's own). A token GitLab denies is never used.
  # printf and pipes, never a here-string: bash < 5.1 (macOS bash 3.2) writes those to a file.
  local candidate unchecked='' dead=0 denied=0 skipped=0 live
  secret=''
  while IFS= read -r candidate; do
    [[ $candidate == '{"apiVersion":"v1"'* ]] || continue
    live=0
    # shellcheck disable=SC2310 # its status is the answer
    pull_token_live "$candidate" || live=$?
    case $live in
      0)
        secret=$candidate
        break
        ;;
      1) dead=$((dead + 1)) ;;
      3) skipped=$((skipped + 1)) ;;
      4) denied=$((denied + 1)) ;;
      *) [[ -n $unchecked ]] || unchecked=$candidate ;;
    esac
  done < <(printf '%s\n' "$out")
  out=
  candidate=
  if [[ -z $secret && -n $unchecked ]]; then
    if [[ $dead -gt 0 || $denied -gt 0 ]]; then
      unchecked=
      warn "GitLab refused a pull token sealed to this node and could not check another: try again"
      return 2
    fi
    warn "Could not check this node's pull token with GitLab: using it unchecked"
    secret=$unchecked
  fi
  unchecked=
  # Denied (not dead): a Secret this release already has is kept, as when opening fails.
  if [[ $rc -eq 0 && -z $secret && $denied -gt 0 ]]; then
    warn "GitLab denied the pull token sealed to this node (403 DENIED: no registry access, or the project shuts this node out)"
    return 2
  fi
  if [[ $rc -eq 0 && -z $secret && $dead -gt 0 ]]; then
    echo "=> GitLab refused the pull token sealed to this node (revoked, expired or without pull access): the public image path applies"
    return 1
  fi
  if [[ $rc -eq 0 && -z $secret && $skipped -gt 0 ]]; then
    local project
    project=$(pull_project)
    echo "=> No pull token sealed to this node is for $project: the public image path applies"
    return 1
  fi
  # Server-side apply: a client-side apply would copy the token into the
  # last-applied-configuration annotation, which kubectl describe prints.
  if [[ $rc -eq 0 && -n $secret ]]; then
    if printf '%s\n' "$secret" | kubectl -n "$NAME" apply --server-side --force-conflicts --field-manager=node-launcher -f - >/dev/null; then
      secret=
      echo "=> Applied the $PULL_SECRET Secret for the private $release image"
      pull_secret_args
      return 0
    fi
    secret=
    warn "Could not apply the $PULL_SECRET Secret for the private $release image"
    return 2
  fi
  secret=
  if [[ $rc -eq 3 ]]; then
    echo "=> No live pull token for this node in pull-tokens/$NET/$release: the public image path applies"
    return 1
  fi
  warn "Could not open this node's $release pull token (exit $rc)"
  return 2
}

setup_pull_secret() {
  [[ $TYPE == validator || $TYPE == genesis ]] || return 0
  # Shell tracing (bash -x) would print the token: keep it off in here.
  local xtrace='' dir dirs=() release='' rc=0
  [[ $- == *x* ]] && xtrace=1 && set +x
  PULL_SECRET_DROP=
  if [[ -L pull-tokens || -L pull-tokens/$NET ]]; then
    warn "pull-tokens/$NET is a symlink: not using a pull token"
  elif [[ -d pull-tokens/$NET ]]; then
    while IFS= read -r dir; do
      dirs+=("$dir")
    done < <(find "pull-tokens/$NET" -mindepth 1 -maxdepth 1 -type d || true)
  fi
  if [[ ${#dirs[@]} -eq 0 ]]; then
    # No private release in flight: a pull Secret left from the last one goes after the upgrade.
    PULL_SECRET_DROP=1
    rc=1
  elif [[ ${#dirs[@]} -gt 1 ]]; then
    warn "More than one release in pull-tokens/$NET: not using a pull token"
    rc=1
  else
    release=${dirs[0]##*/}
    # shellcheck disable=SC2310 # its status says which path applies
    pull_secret_apply "${dirs[0]}" || rc=$?
    if [[ $rc -eq 2 || $rc -eq 3 ]] && [[ $(kubectl -n "$NAME" get secret "$PULL_SECRET" \
      -o jsonpath='{.metadata.annotations.node-launcher\.thorchain\.org/pull-token-release}' 2>/dev/null || true) == "$release" ]]; then
      # A hiccup must not take a working pull secret away from the pods.
      warn "Keeping the $PULL_SECRET Secret from the last update for the private $release image"
      pull_secret_args
      rc=0
    fi
  fi
  if [[ $rc -ne 0 ]]; then
    pull_keyring_fallback
    pull_patch_guard
    if [[ -n $PULL_ANY_PRIVATE ]]; then
      pull_no_token_banner "$release"
      # A failure (not "no token") must not pass unnoticed: this node expected the release.
      if [[ $rc -eq 2 ]]; then
        if [[ -n ${TC_NO_CONFIRM-} && ${PULL_TOKEN_OPTIONAL-} != 1 ]]; then
          die "Could not use this node's pull token: fix the cause above and run make update again (PULL_TOKEN_OPTIONAL=1 deploys without it)"
        fi
        confirm
      fi
    fi
  fi
  [[ -n $xtrace ]] && set -x
  return 0
}

# After a successful upgrade without a private release, drop the pull Secret of the last one.
pull_secret_drop() {
  [[ -n ${PULL_SECRET_DROP-} ]] || return 0
  kubectl -n "$NAME" delete secret "$PULL_SECRET" --ignore-not-found >/dev/null 2>&1 || true
}

# For make status: a node that has not updated since the public flip still references the
# private release image, which stops pulling once the release's tokens are revoked. Warn while
# the live deployment references a private image the version map no longer uses.
pull_private_refs_warning() {
  local map=thornode-stack/$NET.yaml images image
  [[ -f $map ]] || return 0
  # Every image it names: the image fields, and the version map's per-container (bifrost) ones.
  images=$(kubectl -n "$NAME" get cosmosfullnode thornode -o json 2>/dev/null |
    jq -r '[.. | objects | .image? | strings] + [.spec.chain.versions[]? | (.containers // {}) | .[] | strings] |
      unique | .[]' 2>/dev/null || true)
  for image in $images; do
    # shellcheck disable=SC2310 # a yes/no test
    if pull_image_is_private "$image" && ! grep -qF -- "$image" "$map"; then
      warn "This node still runs the private release image ($image) that the version map no longer uses: run make update"
      return 0
    fi
  done
  return 0
}

deploy_genesis() {
  local args
  [[ $NET =~ ^(mainnet|stagenet|chainnet)$ ]] && args="--set global.passwordSecret=thornode-password"
  setup_pull_secret
  helm diff upgrade -C 3 --install "$NAME" ./thornode-stack -n "$NAME" \
    $args $EXTRA_ARGS \
    --set global.mnemonicSecret=thornode-mnemonic \
    --set global.net="$NET" \
    --set thornode.type="genesis"
  echo -e "=> Changes for a $boldgreen$TYPE$reset THORNode on $boldgreen$NET$reset named $boldgreen$NAME$reset"
  confirm
  helm upgrade --install "$NAME" ./thornode-stack -n "$NAME" \
    --create-namespace $args $EXTRA_ARGS \
    --set global.mnemonicSecret=thornode-mnemonic \
    --set global.net="$NET" \
    --set thornode.type="genesis" || return
  pull_secret_drop
}

deploy_validator() {
  local args
  [[ $NET =~ ^(mainnet|stagenet|chainnet)$ ]] && args="--set global.passwordSecret=thornode-password"
  setup_pull_secret
  helm diff upgrade -C 3 --install "$NAME" ./thornode-stack -n "$NAME" \
    $args $EXTRA_ARGS \
    --set global.mnemonicSecret=thornode-mnemonic \
    --set global.net="$NET" \
    --set thornode.type="validator"
  echo -e "=> Changes for a $boldgreen$TYPE$reset THORNode on $boldgreen$NET$reset named $boldgreen$NAME$reset"
  confirm
  helm upgrade --install "$NAME" ./thornode-stack -n "$NAME" \
    --create-namespace $args $EXTRA_ARGS \
    --set global.mnemonicSecret=thornode-mnemonic \
    --set global.net="$NET" \
    --set thornode.type="validator" || return
  pull_secret_drop
}

deploy_fullnode() {
  pull_fullnode_guard
  helm diff upgrade -C 3 --install "$NAME" ./thornode-stack -n "$NAME" \
    $args $EXTRA_ARGS \
    --set global.mnemonicSecret=thornode-mnemonic \
    --set global.net="$NET" \
    --set midgard.enabled=true,thornode.bifrost.enabled=false,thornode.bifrost.xmrSigner.enabled=false \
    --set bitcoin-daemon.enabled=false,bitcoin-cash-daemon.enabled=false \
    --set litecoin-daemon.enabled=false,ethereum-daemon.enabled=false \
    --set dogecoin-daemon.enabled=false,gaia-daemon.enabled=false \
    --set avalanche-daemon.enabled=false,binance-smart-daemon.enabled=false \
    --set xrp-daemon.enabled=false,cardano-daemon.enabled=false \
    --set tron-daemon.enabled=false \
    --set monero-daemon.enabled=false \
    --set thornode.type="fullnode",gateway.validator=false,gateway.midgard=true,gateway.rpc.limited=false,gateway.api=true
  echo -e "=> Changes for a $boldgreen$TYPE$reset THORNode on $boldgreen$NET$reset named $boldgreen$NAME$reset"
  confirm
  helm upgrade --install "$NAME" ./thornode-stack -n "$NAME" \
    --create-namespace $EXTRA_ARGS \
    --set global.mnemonicSecret=thornode-mnemonic \
    --set global.net="$NET" \
    --set midgard.enabled=true,thornode.bifrost.enabled=false,thornode.bifrost.xmrSigner.enabled=false \
    --set bitcoin-daemon.enabled=false,bitcoin-cash-daemon.enabled=false \
    --set litecoin-daemon.enabled=false,ethereum-daemon.enabled=false \
    --set dogecoin-daemon.enabled=false,gaia-daemon.enabled=false \
    --set avalanche-daemon.enabled=false,binance-smart-daemon.enabled=false \
    --set xrp-daemon.enabled=false,cardano-daemon.enabled=false \
    --set tron-daemon.enabled=false \
    --set monero-daemon.enabled=false \
    --set thornode.type="fullnode",gateway.validator=false,gateway.midgard=true,gateway.rpc.limited=false,gateway.api=true
}

disable_cosmosfullnode() {
  DEPLOYMENT_NAME=$1
  POD_NAME=$2
  spec=$(
    cat <<EOF
{
  "spec": {
    "instanceOverrides": {
      "${POD_NAME}-0": {
        "disable": "Pod"
      }
    }
  }
}
EOF
  )
  kubectl -n ${NAME} patch cosmosfullnodes "${DEPLOYMENT_NAME}" -p "$spec" --type=merge
}

enable_cosmosfullnode() {
  DEPLOYMENT_NAME=$1
  POD_NAME=$2
  spec=$(
    cat <<EOF
{
  "spec": {
    "instanceOverrides": {
      "${POD_NAME}-0": null
    }
  }
}
EOF
  )
  kubectl -n ${NAME} patch cosmosfullnodes "${DEPLOYMENT_NAME}" -p "$spec" --type=merge
}
