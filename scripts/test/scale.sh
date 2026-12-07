#!/usr/bin/env bash
# Regression tests for `make scale-up` / `make scale-down` (scale_services in
# scripts/core.sh), in three parts:
#   1. refers_to, which decides whether a pod spec waits on a dependency.
#   2. refers_to against the rendered charts, so startup_deps in core.sh cannot
#      drift from the init containers it mirrors. Needs helm; outside CI it is
#      skipped with a warning when helm is missing.
#   3. The real scripts against scripts/test/kubectl.sh, a stand-in kubectl that
#      serves a fake namespace and records mutations instead of making them,
#      checking the exit status, why a run failed, and the exact ordered
#      mutations.
#   4. ask_yes, the y/n prompt behind confirm, make_snapshot and the asgard
#      rescan.
set -euo pipefail

cd "$(dirname "$0")/../.."
WORK=$(mktemp -d)
BIN=${WORK}/bin
trap 'rm -rf "$WORK"' EXIT

mkdir "${BIN}"
ln -s "${PWD}/scripts/test/kubectl.sh" "${BIN}/kubectl"

passed=0
failed=0
skipped=''

# report NAME OK DETAIL: count one case, printing DETAIL when it failed.
report() {
  local line
  if (($2)); then
    passed=$((passed + 1))
    echo "ok   $1"
    return
  fi
  failed=$((failed + 1))
  echo "FAIL $1"
  while IFS= read -r line; do
    echo "     ${line}"
  done <<<"$3"
}

# 1. refers_to on its own.

refers_to_src=$(sed -n '/^refers_to() {/,/^}/p' scripts/core.sh)
if [[ -z ${refers_to_src} ]]; then
  echo "refers_to() not found in scripts/core.sh: was it renamed or reformatted?" >&2
  exit 1
fi
eval "${refers_to_src}"

# ref NAMESPACE DEP WANT TEXT: whether refers_to finds DEP in TEXT (yes|no).
ref() {
  local got=no ok=0
  NAME=$1 refers_to "$2" "$4" && got=yes
  [[ ${got} == "$3" ]] && ok=1
  report "refers_to $2 in $1: $4" "${ok}" "want $3, got ${got}"
}

# shellcheck disable=SC2016 # pod-spec text; its variables expand in the pod
{
  ref thornode thornode yes 'until nc -zv thornode:1317; do'
  ref thornode thornode yes 'a:1,thornode:1317'
  ref thornode thornode yes 'until nc -zv thornode.thornode:1317; do'
  ref thornode thornode yes 'http://thornode.thornode.svc:1317'
  ref thornode thornode yes 'http://thornode.thornode.svc.cluster.local:1317/'
  ref thornode thornode yes 'thornode.thornode.svc.cluster.local.:1317'
  ref thornode thornode yes 'http://thornode.thornode.svc.example.internal:1317'
  ref analytics thornode no 'http://thornode.thornode.svc.example.internal:1317'
  ref thornode thornode yes '"command":["sh","-c","true\u0026\u0026nc -zv thornode:1317"]'
  ref thornode thornode yes '"command":["sh","-c","nc -zv \u003cthornode:1317\u003e"]'
  ref thornode thornode no '"command":["sh","-c","true\u0026\u0026nc -zv thornode-api:1317"]'
  ref thornode thornode yes '"command":["sh","-c","set -e\nnc -zv thornode:1317"]'
  ref thornode thornode yes 'until nc -zv ${THOR_HOST:-thornode}:1317; do'
  ref thornode thornode no 'until nc -zv ${THOR_HOST:-thornode.other}:1317; do'
  ref analytics thornode no 'until nc -zv thornode.thornode:1317; do'
  ref analytics thornode no 'http://thornode.thornode.svc.cluster.local:1317'
  ref analytics thornode no 'thornode-api.thornode:1317'
  ref thornode thornode no 'thornode-0.thornode.svc:1317'
  ref thornode thornode no 'registry.gitlab.com/thorchain/thornode:3.21.0'
  ref thornode thornode no '{"image":"thornode:3.21.0"}'
  ref thornode midgard-timescaledb yes 'export INDEX=${HOSTNAME##*-}; until nc -zv midgard-timescaledb-$INDEX.midgard-timescaledb:5432; do'
  ref thornode midgard-timescaledb yes 'midgard-timescaledb-${INDEX}.midgard-timescaledb:5432'
  ref thornode midgard-timescaledb yes 'midgard-timescaledb-0.midgard-timescaledb.thornode.svc.cluster.local:5432'
  ref thornode midgard-timescaledb yes 'midgard-timescaledb:5432'
  ref thornode midgard-timescaledb no 'midgard-timescaledb-0.midgard-timescaledb.other.svc.cluster.local:5432'
  ref tdaemons ethereum-daemon yes '{"name":"BASE_NODE_L1_BEACON","value":"http://ethereum-daemon:3500"}'
  ref tdaemons ethereum-daemon no 'https://beacon.example.com'
  ref tdaemons ethereum-daemon no 'x-ethereum-daemon:3500'
  ref tdaemons ethereum-daemon no 'ethereum-daemon-old:3500'
}

# 2. refers_to against the charts startup_deps mirrors.

# chart CHART TEMPLATE DEP WANT [HELM_ARGS...]: whether CHART's rendered
# TEMPLATE, installed as release CHART in namespace thornode, refers to DEP.
chart() {
  local chart=$1 template=$2 dep=$3 want=$4 rendered got=no ok=0
  shift 4
  if ! rendered=$(helm template "${chart}" "./${chart}" -s "templates/${template}" "$@" 2>&1); then
    report "${chart} ${template} $*: ${dep}" 0 "helm template failed: ${rendered}"
    return
  fi
  NAME=thornode refers_to "${dep}" "${rendered}" && got=yes
  [[ ${got} == "${want}" ]] && ok=1
  report "${chart} ${template} $*: ${dep} ${want}" "${ok}" "want ${want}, got ${got}"
}

# Bifrost reaches the local thornode four ways (the init-thorchain wait, API,
# RPC and ebifrost), any of which makes it wait on thornode. Moving all four
# to another namespace must leave nothing else in the rendered file that
# refers_to reads as the local thornode.
bifrost_elsewhere=(
  --set bifrost.thorApi=thornode.other-ns:1317
  --set bifrost.thorDaemon.mainnet=thornode.other-ns:27147
  --set bifrost.thorEBifrost.mainnet=thornode.other-ns:50051
  --set bifrost.env.THOR_SEED_NODES_ENDPOINT=http://thornode.other-ns:1317/thorchain/nodes
)
if command -v helm >/dev/null; then
  chart midgard statefulset.yaml midgard-timescaledb yes
  chart midgard statefulset.yaml thornode yes
  chart midgard statefulset.yaml thornode no --set thorApi=thornode.other-ns:1317
  chart thornode cosmosfullnode.yaml thornode yes
  chart thornode cosmosfullnode.yaml thornode no "${bifrost_elsewhere[@]}"
  chart base-daemon deployment.yaml ethereum-daemon yes
  chart base-daemon deployment.yaml ethereum-daemon no --set l1Rpc=https://rpc.example.com --set l1Beacon=https://beacon.example.com
elif [[ -n ${CI-} ]]; then
  echo "helm is required to check the charts (scripts/install-helm.sh)" >&2
  exit 1
else
  skipped="the chart checks (helm not found, see scripts/install-helm.sh)"
  echo "WARNING: skipping ${skipped}" >&2
fi

# 3. The scale scripts.

# check NAME WANT WANT_MUTATIONS SCRIPT SERVICE [VAR=VALUE...]
# WANT is ok, ok:TEXT or fail:TEXT: the exit status, and TEXT that the output
# must contain. WANT_MUTATIONS lists "up|down:TARGET" in order, where TARGET is
# CFN/POD for a CosmosFullNode pod and KIND/NAME otherwise. NAMESPACE=x in the
# variables sets $NAME. STDIN=x leaves confirmation on and answers x, or
# nothing at all (end of input) when x is empty; without it TC_NO_CONFIRM=1
# skips the prompt.
check() {
  local name=$1 want=$2 want_mutations=$3 script=$4 service=$5
  shift 5
  local namespace=thornode stdin='' no_confirm=1 rc=0 status=ok got out var
  local -a vars=()
  for var in "$@"; do
    case ${var} in
      NAMESPACE=*) namespace=${var#NAMESPACE=} ;;
      STDIN=*)
        stdin=${var#STDIN=}
        no_confirm=
        ;;
      *) vars+=("${var}") ;;
    esac
  done
  : >"${WORK}/log"
  : >"${WORK}/stdin"
  [[ -n ${stdin} ]] && echo "${stdin}" >"${WORK}/stdin"
  out=$(env -i HOME="${WORK}" TERM=dumb PATH="${BIN}:/usr/bin:/bin" MOCK_LOG="${WORK}/log" \
    NET=mainnet NAME="${namespace}" SERVICE="${service}" TC_NO_CONFIRM="${no_confirm}" \
    "${vars[@]}" bash "./scripts/${script}.sh" 2>&1 <"${WORK}/stdin") || rc=$?
  got=$(sed 's/ /:/' "${WORK}/log" | paste -sd' ' -)
  ((rc == 0)) || status=fail
  local ok=1 text=${want#*:}
  [[ ${want} == *:* ]] || text=''
  [[ ${status} == "${want%%:*}" && ${got} == "${want_mutations}" && ${out} == *"${text}"* ]] || ok=0
  report "${name}" "${ok}" "exit: want ${want%%:*}, got ${status} (${rc})
output must contain: ${text}
mutations: want [${want_mutations}]
           got  [${got}]
${out}"
}

objs="MOCK_OBJS=cosmosfullnode/thornode cosmosfullnode/gaia-daemon sts/midgard sts/midgard-timescaledb deploy/gateway sts/bitcoin-daemon deploy/ethereum-daemon deploy/base-daemon"
all_down="down:thornode/thornode down:thornode/bifrost down:deploy/gateway down:sts/midgard down:gaia-daemon/gaia-daemon down:deploy/ethereum-daemon down:sts/bitcoin-daemon down:deploy/base-daemon"
all_down_fullnode="down:thornode/thornode down:deploy/gateway down:sts/midgard down:gaia-daemon/gaia-daemon down:deploy/ethereum-daemon down:sts/bitcoin-daemon down:deploy/base-daemon"
all_up_fullnode="up:thornode/thornode up:deploy/gateway up:sts/midgard up:gaia-daemon/gaia-daemon up:deploy/ethereum-daemon up:sts/bitcoin-daemon up:deploy/base-daemon"
all_up="up:thornode/thornode up:thornode/bifrost up:deploy/gateway up:sts/midgard up:gaia-daemon/gaia-daemon up:deploy/ethereum-daemon up:sts/bitcoin-daemon up:deploy/base-daemon"
refused="scale it up first (SERVICE=thornode)"

# SERVICE=all only touches deployed entries of SERVICES, and any failed lookup
# aborts before anything is scaled.
check "down all: validator" ok "${all_down}" scale-down all "${objs}" MOCK_BIFROST=1
check "down all: fullnode has no bifrost" ok "${all_down_fullnode}" scale-down all "${objs}"
check "down all: kubectl warnings on stderr" ok "${all_down}" scale-down all "${objs}" MOCK_BIFROST=1 MOCK_WARN=1
check "down all: connection refused" "fail:could not look up 'thornode'" "" scale-down all "${objs}" MOCK_FAIL=conn
check "down all: deployments forbidden" "fail:could not look up 'gateway'" "" scale-down all "${objs}" MOCK_BIFROST=1 MOCK_FAIL=rbac:deploy
check "down all: cosmosfullnodes forbidden" "fail:could not look up 'thornode'" "" scale-down all "${objs}" MOCK_BIFROST=1 MOCK_FAIL=rbac:cosmosfullnode
check "down all: no CRD, still finds deploy/sts" ok "down:deploy/gateway down:sts/midgard down:deploy/ethereum-daemon down:sts/bitcoin-daemon down:deploy/base-daemon" scale-down all "${objs}" MOCK_NOCRD=1
check "down all: nothing deployed" "fail:no known service is deployed" "" scale-down all "MOCK_OBJS="
check "down all: never touches midgard-timescaledb" ok "${all_down}" scale-down all "${objs}" MOCK_BIFROST=1
check "down all: scale call fails" "fail:failed to scale down" "" scale-down all "${objs}" MOCK_BIFROST=1 MOCK_FAIL_MUTATE=1
check "up all: validator" ok "${all_up}" scale-up all "${objs}" MOCK_BIFROST=1
check "up all: statefulsets forbidden" "fail:could not look up 'midgard'" "" scale-up all "${objs}" MOCK_BIFROST=1 MOCK_FAIL=rbac:sts

# One service.
check "up gaia: alias for gaia-daemon" ok "up:gaia-daemon/gaia-daemon" scale-up gaia "${objs}"
check "up bifrost: validator" ok "up:thornode/bifrost" scale-up bifrost "${objs}" MOCK_BIFROST=1
check "up bifrost: fullnode refuses" "fail:fullnode deployment?" "" scale-up bifrost "${objs}"
check "down bifrost: cosmosfullnodes forbidden" "fail:could not look up 'bifrost'" "" scale-down bifrost "${objs}" MOCK_FAIL=rbac:cosmosfullnode
check "down xrp: not deployed" "fail:Service 'xrp' not found" "" scale-down xrp "${objs}"
check "down gaia: connection refused" "fail:could not look up 'gaia'" "" scale-down gaia "${objs}" MOCK_FAIL=conn
check "down bitcoin: no CRD" ok "down:sts/bitcoin-daemon" scale-down bitcoin "${objs}" MOCK_NOCRD=1
check "down midgard: leaves its database up" ok "down:sts/midgard" scale-down midgard "${objs}"

# Startup dependencies: what a service waits on comes up first, or the scale
# up is refused, never reported OK over a hang.
check "up all: thornode down is in the plan, not refused" ok "${all_up}" scale-up all "${objs}" MOCK_BIFROST=1 "MOCK_DOWN=cosmosfullnode/thornode"
check "up all: thornode, midgard and database down" ok "up:sts/midgard-timescaledb ${all_up}" scale-up all "${objs}" MOCK_BIFROST=1 "MOCK_DOWN=cosmosfullnode/thornode sts/midgard sts/midgard-timescaledb"
check "up all: only the database down" ok "up:sts/midgard-timescaledb ${all_up_fullnode}" scale-up all "${objs}" "MOCK_DOWN=sts/midgard-timescaledb"
check "up midgard: database down comes up first" "ok:scaling it up too" "up:sts/midgard-timescaledb up:sts/midgard" scale-up midgard "${objs}" "MOCK_DOWN=sts/midgard sts/midgard-timescaledb"
check "up midgard: database up" ok "up:sts/midgard" scale-up midgard "${objs}" "MOCK_DOWN=sts/midgard"
check "up midgard: thornode down refuses" "fail:${refused}" "" scale-up midgard "${objs}" "MOCK_DOWN=sts/midgard cosmosfullnode/thornode"
check "up midgard: thornode disable=All refuses" "fail:${refused}" "" scale-up midgard "${objs}" "MOCK_DOWN=sts/midgard cosmosfullnode/thornode" MOCK_DISABLE=All
check "up midgard: FQDN thornode down refuses" "fail:${refused}" "" scale-up midgard "${objs}" "MOCK_DOWN=sts/midgard cosmosfullnode/thornode" MOCK_THORAPI=thornode.thornode.svc.cluster.local:1317
check "up midgard: thornode in another namespace (FQDN)" ok "up:sts/midgard" scale-up midgard "${objs}" "MOCK_DOWN=sts/midgard cosmosfullnode/thornode" MOCK_THORAPI=thornode.other-ns.svc:1317
check "up midgard: thornode in namespace thornode, run elsewhere" ok "up:sts/midgard" scale-up midgard "${objs}" NAMESPACE=analytics "MOCK_DOWN=sts/midgard cosmosfullnode/thornode" MOCK_THORAPI=thornode.thornode:1317
check "up midgard: thornode not deployed warns" "ok:no thornode is deployed" "up:sts/midgard" scale-up midgard "MOCK_OBJS=sts/midgard sts/midgard-timescaledb" "MOCK_DOWN=sts/midgard"
check "up midgard: database scale unreadable" "fail:could not check what the services wait on" "" scale-up midgard "${objs}" "MOCK_DOWN=sts/midgard" MOCK_FAIL_REPLICAS=1
check "up bifrost: thornode down refuses" "fail:${refused}" "" scale-up bifrost "${objs}" MOCK_BIFROST=1 "MOCK_DOWN=cosmosfullnode/thornode"
check "up base: ethereum-daemon down refuses" "fail:scale it up first (SERVICE=ethereum-daemon)" "" scale-up base "${objs}" "MOCK_DOWN=deploy/base-daemon deploy/ethereum-daemon"
check "up base: external L1" ok "up:deploy/base-daemon" scale-up base "${objs}" MOCK_EXT_L1=1 "MOCK_DOWN=deploy/base-daemon deploy/ethereum-daemon"
check "up base: ethereum-daemon not deployed" "ok:no ethereum-daemon is deployed" "up:deploy/base-daemon" scale-up base "MOCK_OBJS=cosmosfullnode/thornode deploy/base-daemon" "MOCK_DOWN=deploy/base-daemon"

# No answer is not a yes: end of input at the confirm prompt or the service
# menu stops before anything is scaled.
check "down all: confirm answered n" fail "" scale-down all "${objs}" STDIN=n
check "down all: confirm at end of input" "fail:no answer, aborting" "" scale-down all "${objs}" STDIN=
check "down: menu at end of input" "fail:no selection (end of input), aborting" "" scale-down "" "${objs}" STDIN=
check "up midgard: confirm answered y" ok "up:sts/midgard-timescaledb up:sts/midgard" scale-up midgard "${objs}" "MOCK_DOWN=sts/midgard sts/midgard-timescaledb" STDIN=y
snap="MOCK_OBJS=crd/volumesnapshots.snapshot.storage.k8s.io pvc/thornode"
check "snapshot: confirm at end of input" "fail:no answer, aborting" "" snapshot thornode "${snap}" STDIN=
check "snapshot: confirm answered n" ok "" snapshot thornode "${snap}" STDIN=n
# Enter picks the default channel and "hello" is the message, then input ends
# at the "Is this message correct?" prompt.
check "relay: confirm at end of input" "fail:no answer, exiting" "" relay "" NODE_RELAY_URL=https://relay.example $'STDIN=\nhello'
check "relay: confirm answered n" ok "" relay "" NODE_RELAY_URL=https://relay.example $'STDIN=\nhello\nn'

# A dependency already in the plan keeps its SERVICES position (only hidden
# ones such as midgard-timescaledb are moved to the front), so in SERVICES
# every dependency must come before the services that wait on it.
# shellcheck disable=SC2016 # the script runs in the inner bash, after core.sh
order=$(env -i HOME="${WORK}" TERM=dumb PATH="/usr/bin:/bin" bash -c '
  source ./scripts/core.sh || exit 1
  for i in "${!SERVICES[@]}"; do
    for dep in $(startup_deps "${SERVICES[i]}"); do
      for j in "${!SERVICES[@]}"; do
        if [[ ${SERVICES[j]} == "${dep}" ]] && ((j > i)); then
          echo "${dep} comes after ${SERVICES[i]}, which waits on it"
        fi
      done
    done
  done
  echo "checked ${#SERVICES[@]} services"' 2>/dev/null) || true
ok=0
[[ ${order} == "checked "[1-9]* ]] && ok=1
report "SERVICES lists each startup dependency before what waits on it" "${ok}" "${order}"

# 4. ask_yes.

# ask NAME WANT INPUT: ask_yes reading INPUT (printf %b, so \n is a newline);
# WANT is yes, no, or abort (exits saying there was no answer).
ask() {
  local out rc=0 got=other ok=0
  out=$(printf '%b' "$3" | env -i HOME="${WORK}" TERM=dumb PATH="/usr/bin:/bin" \
    bash -c 'source ./scripts/core.sh && ask_yes "Proceed?"' 2>&1) || rc=$?
  if [[ ${out} == *"no answer, aborting"* ]]; then
    ((rc != 0)) && got=abort
  elif ((rc == 0)); then
    got=yes
  elif ((rc == 1)); then
    got=no
  fi
  [[ ${got} == "$2" ]] && ok=1
  report "ask_yes: $1" "${ok}" "want $2, got ${got} (exit ${rc})
${out}"
}

ask "y" yes 'y\n'
ask "y without a newline at end of input" yes 'y'
ask "n" no 'n\n'
ask "empty line" no '\n'
ask "yes is not y" no 'yes\n'
ask "Y is not y" no 'Y\n'
ask "end of input" abort ''

echo
echo "${passed} passed, ${failed} failed"
[[ -z ${skipped} ]] || echo "skipped ${skipped}"
((failed == 0))
