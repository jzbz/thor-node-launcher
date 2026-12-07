#!/usr/bin/env bash
# Stand-in kubectl for scripts/test/scale.sh, which puts it on PATH as kubectl.
# It answers the reads the scale scripts make from a fake namespace described
# by environment variables, and records each mutation as "up|down TARGET" in
# $MOCK_LOG instead of making it. Like kubectl, a get of a missing object fails
# unless --ignore-not-found is given.
#
#   MOCK_OBJS           objects that exist: "cosmosfullnode/thornode sts/midgard ..."
#   MOCK_BIFROST=1      the thornode CosmosFullNode declares a bifrost pod
#   MOCK_DOWN           objects scaled down: "sts/midgard cosmosfullnode/thornode ..."
#   MOCK_DISABLE        disable value of a scaled-down CosmosFullNode pod (default Pod)
#   MOCK_THORAPI        thornode address in midgard's init-thor (default thornode:1317)
#   MOCK_EXT_L1=1       base-daemon uses an external L1 beacon, not ethereum-daemon
#   MOCK_FAIL=conn      every call fails as if the API server were unreachable
#   MOCK_FAIL=rbac:KIND reads of KIND are forbidden
#   MOCK_FAIL_REPLICAS  reads of .spec.replicas are forbidden
#   MOCK_NOCRD=1        the CosmosFullNode CRD is not installed
#   MOCK_FAIL_MUTATE=1  patch and scale are forbidden
#   MOCK_WARN=1         reads print a client-side warning on stderr

verb='' kind='' name='' jsonpath='' patch='' ignore_not_found=''
args=("$@")
i=0
while ((i < ${#args[@]})); do
  arg=${args[i]}
  case ${arg} in
    -n)
      i=$((i + 2))
      continue
      ;;
    -o)
      jsonpath=${args[i + 1]}
      i=$((i + 2))
      continue
      ;;
    -l | --selector)
      i=$((i + 2))
      continue
      ;;
    -p)
      patch=${args[i + 1]}
      i=$((i + 2))
      continue
      ;;
    --replicas=*) patch=${arg#--replicas=} ;;
    --ignore-not-found | --ignore-not-found=true) ignore_not_found=1 ;;
    --ignore-not-found=false) ignore_not_found='' ;;
    -*) ;;
    *)
      if [[ -z ${verb} ]]; then
        verb=${arg}
      elif [[ -z ${kind} && ${arg} == */* ]]; then
        kind=${arg%%/*}
        name=${arg#*/}
      elif [[ -z ${kind} ]]; then
        kind=${arg}
      elif [[ -z ${name} ]]; then
        name=${arg}
      fi
      ;;
  esac
  i=$((i + 1))
done

if [[ ${MOCK_FAIL-} == conn ]]; then
  echo "The connection to the server localhost:8080 was refused - did you specify the right host or port?" >&2
  exit 1
fi

# is_down OBJ: whether OBJ ("kind/name") is listed in MOCK_DOWN.
is_down() {
  [[ " ${MOCK_DOWN-} " == *" $1 "* ]]
}

# pod_spec NAME: the pod template of a Deployment or StatefulSet.
pod_spec() {
  case $1 in
    midgard)
      local thor_api=${MOCK_THORAPI:-thornode:1317}
      # The commands of midgard/templates/statefulset.yaml, as jsonpath prints them.
      # shellcheck disable=SC2016 # $INDEX and $HOSTNAME are expanded in the pod, not here
      printf '{"initContainers":[{"name":"init-database","command":["sh","-c","export INDEX=${HOSTNAME##*-}; until nc -zv midgard-timescaledb-$INDEX.midgard-timescaledb:5432; do echo waiting for timescale database; sleep 2; done"]},{"name":"init-thor","command":["sh","-c","until nc -zv %s; do echo waiting for thornode; sleep 2; done"]}]}\n' "${thor_api}"
      ;;
    base-daemon)
      local beacon=http://ethereum-daemon:3500
      [[ -n ${MOCK_EXT_L1-} ]] && beacon=https://beacon.example.com
      printf '{"containers":[{"name":"base-daemon","env":[{"name":"BASE_NODE_L1_BEACON","value":"%s"}]}]}\n' "${beacon}"
      ;;
    *) echo '{"containers":[]}' ;;
  esac
}

case ${verb} in
  patch | scale)
    if [[ -n ${MOCK_FAIL_MUTATE-} ]]; then
      echo "Error from server (Forbidden): ${verb} is forbidden" >&2
      exit 1
    fi
    if [[ ${verb} == scale ]]; then
      direction=up
      [[ ${patch} == 0 ]] && direction=down
      echo "${direction} ${kind}${name:+/${name}}" >>"${MOCK_LOG}"
    else
      # {"spec":{"instanceOverrides":{"POD-0": {"disable": "Pod"} | null}}}
      pod=${patch#*\"instanceOverrides\"*\"}
      pod=${pod%%-0\"*}
      direction=up
      [[ ${patch} == *'"disable"'* ]] && direction=down
      echo "${direction} ${name}/${pod}" >>"${MOCK_LOG}"
    fi
    echo "${kind} ${name} patched"
    exit 0
    ;;
  get)
    if [[ ${MOCK_FAIL-} == "rbac:${kind}" ]]; then
      echo "Error from server (Forbidden): ${kind} is forbidden" >&2
      exit 1
    fi
    if [[ ${kind} == cosmosfullnode && -n ${MOCK_NOCRD-} ]]; then
      echo 'error: the server doesn'"'"'t have a resource type "cosmosfullnode"' >&2
      exit 1
    fi
    [[ -n ${MOCK_WARN-} ]] && echo "W1027 memcache.go:287] couldn't get resource list for metrics.k8s.io/v1beta1" >&2
    # A list (no name, e.g. by -l selector) finds nothing, as kubectl does.
    if [[ -z ${name} ]]; then
      echo "No resources found in namespace." >&2
      exit 0
    fi
    if [[ " ${MOCK_OBJS-} " != *" ${kind}/${name} "* ]]; then
      [[ -n ${ignore_not_found} ]] && exit 0
      echo "Error from server (NotFound): ${kind} \"${name}\" not found" >&2
      exit 1
    fi
    case ${jsonpath} in
      '') echo "${kind}/${name}" ;;
      name) echo "${kind}.example/${name}" ;;
      *'additionalVersionedPods[*]'*)
        echo thornode
        [[ -n ${MOCK_BIFROST-} ]] && echo bifrost
        ;;
      *'?(@.name=="bifrost")'*)
        [[ -n ${MOCK_BIFROST-} ]] && echo '{"name":"bifrost","podSpec":{"initContainers":[{"name":"init-thorchain","command":["sh","-c","until nc -zv thornode:1317; do sleep 2; done"]}],"containers":[{"image":"registry.gitlab.com/thorchain/thornode:3.21.0"}]}}'
        ;;
      *instanceOverrides*)
        is_down "cosmosfullnode/${name}" && echo "${MOCK_DISABLE:-Pod}"
        ;;
      *'.spec.replicas'*)
        if [[ -n ${MOCK_FAIL_REPLICAS-} ]]; then
          echo "Error from server (Forbidden): ${kind} is forbidden" >&2
          exit 1
        fi
        if is_down "${kind}/${name}"; then echo 0; else echo 1; fi
        ;;
      *'.spec.template.spec'*) pod_spec "${name}" ;;
      *'.spec.podTemplate'*) echo '{"image":"registry.gitlab.com/thorchain/thornode:3.21.0"}' ;;
      *)
        echo "mock kubectl: unexpected jsonpath: ${jsonpath}" >&2
        exit 9
        ;;
    esac
    exit 0
    ;;
  *) ;;
esac
echo "mock kubectl: unexpected call: $*" >&2
exit 9
