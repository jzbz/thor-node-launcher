#!/usr/bin/env bash

source ./scripts/core.sh

# pull the current pinned alpine/k8s version from thornode chart
get_alpine_img() {
  # shellcheck disable=SC2046,SC2312
  yq -r '.global.images.alpineK8s | "alpine/k8s:" + .tag + "@sha256:" + .hash' \
    <"$(dirname $(readlink -f $0))"/../thornode/values.yaml
}

# prompt for namespace if unset
if [[ -z ${NAME} ]]; then
  read -r -p "=> Enter namespace: " NAME
fi

K="kubectl -n ${NAME}"

# select deployment or cosmosfullnode in namespace
DEPLOYMENTS=$(${K} get deployments --no-headers -o custom-columns=":metadata.name")
COSMOSFULLNODES=$(${K} get cosmosfullnodes --no-headers -o custom-columns=":metadata.name")
DBG_TARGET="deployment"
SPEC_PATH=".spec.template.spec"
if [[ -n ${COSMOSFULLNODES} ]]; then
  echo "=> Select kind to debug"
  menu_default "deployment" "cosmosfullnode"
  DBG_TARGET="${MENU_SELECTED}"
  if [[ ${DBG_TARGET} == "cosmosfullnode" ]]; then
    DEPLOYMENTS=${COSMOSFULLNODES}
  fi
fi
echo "=> Select ${DBG_TARGET} to debug"
menu_default ${DEPLOYMENTS}
DEPLOYMENT_NAME="${MENU_SELECTED}"
POD_NAME="${DEPLOYMENT_NAME}"
DEPLOYMENT=$(${K} get ${DBG_TARGET}/"${DEPLOYMENT_NAME}" -o json)

if [[ ${DBG_TARGET} == "cosmosfullnode" ]]; then
  if [[ ${DEPLOYMENT_NAME} == "thornode" ]]; then
    echo "=> Select cosmosfullnode component"
    SPEC_PATH=".spec.podTemplate"
    menu_default thornode bifrost
    if [[ ${MENU_SELECTED} == "bifrost" ]]; then
      SPEC_PATH=".spec.additionalVersionedPods[0]"
      POD_NAME="bifrost"
    fi
    CONTAINERS=$(jq "${SPEC_PATH}.containers" <<<"${DEPLOYMENT}")
  else
    POD=$(${K} get pod "${DEPLOYMENT_NAME}-0" -o json)
    SPEC_PATH=".spec"
    CONTAINERS=$(jq "${SPEC_PATH}.containers" <<<"${POD}")
  fi
else
  # For regular deployments, extract containers from deployment spec
  CONTAINERS=$(jq "${SPEC_PATH}.containers" <<<"${DEPLOYMENT}")
fi

# select container in deployment if multiple exist
if jq --exit-status 'length == 1' <<<"${CONTAINERS}" >/dev/null; then
  CONTAINER_NAME=$(jq -r '.[0].name' <<<"${CONTAINERS}")
  CONTAINER=$(jq -r '.[0]' <<<"${CONTAINERS}")
elif [[ ${DEPLOYMENT_NAME} != "thornode" ]]; then
  CONTAINER_NAME="node"
  CONTAINER=$(jq -r '.[] | select(.name == "'"${CONTAINER_NAME}"'")' <<<"${CONTAINERS}")
else
  echo "=> Select container to debug"
  CONTAINER_NAMES=$(jq -r '.[].name' <<<"${CONTAINERS}")
  menu_default ${CONTAINER_NAMES}
  CONTAINER_NAME="${MENU_SELECTED}"
  CONTAINER=$(jq -r '.[] | select(.name == "'${CONTAINER_NAME}'")' <<<"${CONTAINERS}")
fi

# select image for debug container
echo "=> Select image for debug container"
DEPLOY_IMAGE=$(jq -r '.image' <<<"${CONTAINER}")
if [[ ${DBG_TARGET} == "cosmosfullnode" ]]; then
  # give last 2 images as options
  DEPLOY_IMAGE=$(jq -r '.spec.chain.versions[-2:]|reverse|.[]|.image' <<<"${DEPLOYMENT}")
fi
menu_default ${DEPLOY_IMAGE} "alpine"
IMAGE="${MENU_SELECTED}"
if [[ ${IMAGE} == "alpine" ]]; then
  IMAGE=$(get_alpine_img)
fi

# confirm deployment and container to debug
echo "=> Debugging ${red}${NAME}${reset}"
echo "Deployment: ${DEPLOYMENT_NAME}"
echo "Container: ${CONTAINER_NAME}"
echo "Image: ${IMAGE}"
confirm

# update container json
CONTAINER=$(jq '.name = "debug-'${POD_NAME}'"' <<<"${CONTAINER}")
CONTAINER=$(jq '.stdin = true' <<<"${CONTAINER}")
CONTAINER=$(jq '.tty = true' <<<"${CONTAINER}")
CONTAINER=$(jq '.image = "'${IMAGE}'"' <<<"${CONTAINER}")
CONTAINER=$(jq '.command = ["sh"]' <<<"${CONTAINER}")
CONTAINER=$(jq '.args = []' <<<"${CONTAINER}")
CONTAINER=$(jq 'del(.startupProbe)' <<<"${CONTAINER}")
CONTAINER=$(jq 'del(.readinessProbe)' <<<"${CONTAINER}")
CONTAINER=$(jq 'del(.livenessProbe)' <<<"${CONTAINER}")

# create the run container spec
SOURCE=$(jq "${SPEC_PATH}" <<<"${DEPLOYMENT}")
if [[ ${DBG_TARGET} == "cosmosfullnode" ]] && [[ ${DEPLOYMENT_NAME} != "thornode" ]]; then
  SOURCE=$(jq "${SPEC_PATH}" <<<"${POD}")
fi
VOLUMES=$(jq ".volumes" <<<"${SOURCE}")
SPEC=$(
  cat <<EOF
{
  "apiVersion": "v1",
  "spec": {
    "containers": [${CONTAINER}],
    "volumes": ${VOLUMES}
  }
}
EOF
)
SPEC=$(with_pull_secrets "${SPEC}" "${SOURCE}")

if [[ ${DBG_TARGET} == "cosmosfullnode" ]]; then
  disable_cosmosfullnode "${DEPLOYMENT_NAME}" "${POD_NAME}"
  ${K} wait --for=delete pods -l app.kubernetes.io/name="${POD_NAME}" --timeout=5m >/dev/null 2>&1 || true
  ${K} run -it --rm debug-"${POD_NAME}" --restart=Never --image="${IMAGE}" --overrides="${SPEC}"
  enable_cosmosfullnode "${DEPLOYMENT_NAME}" "${POD_NAME}"
else
  ${K} scale --replicas=0 deploy/"${DEPLOYMENT_NAME}" --timeout=5m
  ${K} wait --for=delete pods -l app.kubernetes.io/name="${DEPLOYMENT_NAME}" --timeout=5m >/dev/null 2>&1 || true
  ${K} run -it --rm debug-"${DEPLOYMENT_NAME}" --restart=Never --image="${IMAGE}" --overrides="${SPEC}"
  ${K} scale --replicas=1 deploy/"${DEPLOYMENT_NAME}" --timeout=5m
fi
