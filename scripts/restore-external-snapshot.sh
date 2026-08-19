#!/usr/bin/env bash

set -e

source ./scripts/core.sh

# select snapshot provider first, then determine the node
PROVIDERS=("liquify" "node-launcher-provider")
echo "=> Select snapshot provider"
menu "${PROVIDERS[0]}" "${PROVIDERS[@]}"
SNAPSHOT_PROVIDER=${MENU_SELECTED}

if [[ ${SNAPSHOT_PROVIDER} == "node-launcher-provider" ]]; then
  ######################################
  # Node Launcher Provider (S3/XML)    #
  ######################################

  # check xmllint is available
  if ! command -v xmllint >/dev/null 2>&1; then
    echo "=> xmllint command not found, please install libxml2 and/or libxml2-utils"
    exit 1
  fi

  # select network
  NR_NETS=("mainnet" "stagenet" "chainnet")
  echo "=> Select network"
  menu "${NR_NETS[0]}" "${NR_NETS[@]}"
  NET=${MENU_SELECTED}

  read -r -p "=> Enter provider URL: " PROVIDER
  [[ -z ${PROVIDER} ]] && die "Provider URL is required"
  echo

  # get all available snapshot heights
  HEIGHTS=$(
    set -o pipefail
    curl -s "${PROVIDER}/snapshots?prefix=thornode" |
      xmllint --xpath '//*[local-name()="Contents"]/*[local-name()="Key"]/text()' - |
      grep -oE '[0-9]+' |
      sort -nr |
      head -n 10
  )
  readarray -t HEIGHTS <<<"${HEIGHTS}"

  echo "=> Select block height to recover"
  # shellcheck disable=SC2068
  menu "${HEIGHTS[0]}" ${HEIGHTS[@]}
  HEIGHT=${MENU_SELECTED}

  SNAP_FILE="${HEIGHT}.tar.gz"
  FILE_EXT="tar.gz"
  DOWNLOAD_URLS=("${PROVIDER}/snapshots/thornode/${HEIGHT}.tar.gz")

else
  ######################
  # Liquify (REST API) #
  ######################

  # check jq is available for JSON parsing
  if ! command -v jq >/dev/null 2>&1; then
    echo "=> jq command not found, please install jq"
    exit 1
  fi

  API_BASE="https://snapshot-api.liquify.com"

  read -r -p "=> Enter API base URL [${API_BASE}]: " api_base
  API_BASE=${api_base:-${API_BASE}}
  echo

  NETWORK="thorchain"

  # fetch available types for thorchain from the API
  echo "=> Fetching available snapshot types..."
  # trunk-ignore-begin(shellcheck/SC2312)
  TYPES_JSON=$(curl -sf "${API_BASE}/networks/${NETWORK}/types") ||
    die "Failed to fetch types for network ${NETWORK}"

  readarray -t SNAP_TYPES < <(
    echo "${TYPES_JSON}" | jq -r '.types[]'
  )
  # trunk-ignore-end(shellcheck/SC2312)

  if [[ ${#SNAP_TYPES[@]} -eq 0 ]]; then
    die "No snapshot types available for network ${NETWORK}"
  fi

  echo "=> Select snapshot type"
  menu "${SNAP_TYPES[0]}" "${SNAP_TYPES[@]}"
  SNAP_TYPE=${MENU_SELECTED}
  [[ ${SNAP_TYPE} =~ ^[A-Za-z0-9._-]+$ ]] || die "Invalid snapshot type: ${SNAP_TYPE}"

  # get all available snapshots from the API
  echo "=> Fetching available snapshots..."
  # trunk-ignore-begin(shellcheck/SC2312)
  SNAPSHOTS_JSON=$(curl -sf "${API_BASE}/files/by-network/${NETWORK}?type=${SNAP_TYPE}") ||
    die "Failed to fetch snapshots from ${API_BASE}"

  # extract heights (sorted by block_height descending, top 10)
  readarray -t HEIGHTS < <(
    echo "${SNAPSHOTS_JSON}" | jq -r '.files | sort_by(-.block_height) | .[0:10] | .[].block_height'
  )
  # trunk-ignore-end(shellcheck/SC2312)

  if [[ ${#HEIGHTS[@]} -eq 0 ]] || [[ -z ${HEIGHTS[0]} ]]; then
    die "No snapshots found for network=${NETWORK} type=${SNAP_TYPE}"
  fi

  echo "=> Select block height to recover"
  # shellcheck disable=SC2068
  menu "${HEIGHTS[0]}" ${HEIGHTS[@]}
  HEIGHT=${MENU_SELECTED}
  [[ ${HEIGHT} =~ ^[0-9]+$ ]] || die "Invalid block height: ${HEIGHT}"

  # look up the file ID for the selected height
  FILE_ID=$(echo "${SNAPSHOTS_JSON}" | jq -r \
    --argjson h "${HEIGHT}" '.files[] | select(.block_height == $h) | .id' | head -n 1)

  if [[ -z ${FILE_ID} ]]; then
    die "Could not find file ID for height ${HEIGHT}"
  fi
  [[ ${FILE_ID} =~ ^[A-Za-z0-9_-]+$ ]] || die "Invalid file ID: ${FILE_ID}"

  # request signed download URLs
  echo "=> Requesting download URLs..."
  # trunk-ignore-begin(shellcheck/SC2312)
  DOWNLOAD_JSON=$(curl -sf -X POST "${API_BASE}/files/${FILE_ID}/download-url") ||
    die "Failed to get download URLs from ${API_BASE}"

  # extract available regions
  readarray -t REGIONS < <(
    echo "${DOWNLOAD_JSON}" | jq -r '.urls | keys[]'
  )

  if [[ ${#REGIONS[@]} -eq 0 ]]; then
    die "No download URLs returned by the API"
  fi

  # let the user pick a region, or use all as mirrors
  ALL_REGIONS="all (use all regions as mirrors)"
  echo "=> Select download region"
  menu "${ALL_REGIONS}" "${ALL_REGIONS}" "${REGIONS[@]}"
  SELECTED_REGION=${MENU_SELECTED}

  if [[ ${SELECTED_REGION} == "${ALL_REGIONS}" ]]; then
    readarray -t DOWNLOAD_URLS < <(
      echo "${DOWNLOAD_JSON}" | jq -r '.urls | to_entries[].value'
    )
  else
    readarray -t DOWNLOAD_URLS < <(
      echo "${DOWNLOAD_JSON}" | jq -r --arg r "${SELECTED_REGION}" '.urls[$r]'
    )
  fi
  # trunk-ignore-end(shellcheck/SC2312)

  for url in "${DOWNLOAD_URLS[@]}"; do
    [[ ${url} =~ ^https:// ]] || die "Invalid download URL (must be HTTPS): ${url}"
  done

  # determine the file extension from the first URL (strip query params)
  FIRST_URL_PATH="${DOWNLOAD_URLS[0]%%\?*}"
  FILE_EXT="${FIRST_URL_PATH##*.}"
  # handle compound extensions like tar.gz, tar.zst
  case "${FIRST_URL_PATH}" in
    *.tar.gz) FILE_EXT="tar.gz" ;;
    *.tar.zst) FILE_EXT="tar.zst" ;;
    *.tar.lz4) FILE_EXT="tar.lz4" ;;
    *) die "Unsupported file extension: ${FILE_EXT}" ;;
  esac
  SNAP_FILE="${HEIGHT}.${FILE_EXT}"
fi

# now determine which node to restore to
# set NET from the selected network/type if not already set (liquify path)
if [[ -z ${NET-} ]]; then
  case "${SNAP_TYPE}" in
    mainnet*) NET="mainnet" ;;
    stagenet*) NET="stagenet" ;;
    chainnet*) NET="chainnet" ;;
    *) NET="mainnet" ;;
  esac
fi

get_node_name

# trunk-ignore(shellcheck/SC2310)
if ! node_exists; then
  die "No existing THORNode found, make sure this is the correct name"
fi

echo "=> Recovering snapshot at height ${HEIGHT} on THORNode in ${boldgreen}${NAME}${reset}"
echo "   Using ${#DOWNLOAD_URLS[@]} download source(s)"
confirm

# stop thornode
echo "stopping thornode..."
disable_cosmosfullnode thornode thornode
kubectl wait --for=delete pods -l app.kubernetes.io/name=thornode -n "${NAME}" --timeout=5m >/dev/null 2>&1 || true

# create recover pod
echo "creating recover pod"
cat <<EOF | kubectl apply -f -
apiVersion: v1
kind: Pod
metadata:
  name: restore-external-thornode
  namespace: ${NAME}
spec:
  containers:
  - name: recover
    image: alpine:latest@sha256:4edbd2beb5f78b1014028f4fbb99f3237d9561100b6881aabbf5acce2c4f9454
    command:
      - tail
      - -f
      - /dev/null
    volumeMounts:
    - mountPath: /root
      name: data
  volumes:
  - name: data
    persistentVolumeClaim:
      claimName: thornode
EOF

# reset node state
echo "waiting for recover pod to be ready..."
kubectl wait --for=condition=ready pods/restore-external-thornode -n "${NAME}" --timeout=5m >/dev/null 2>&1

echo "backing up config and priv_validator_state.json..."
kubectl exec -n "${NAME}" -it restore-external-thornode -- sh -c \
  'if [ -d /root/.thornode/config ]; then
    cp -a /root/.thornode/config /root/config.bak
  fi
  if [ -f /root/.thornode/data/priv_validator_state.json ]; then
    cp /root/.thornode/data/priv_validator_state.json /root/priv_validator_state.json.bak
  fi'

echo "clearing existing data directory..."
kubectl exec -n "${NAME}" -it restore-external-thornode -- rm -rf /root/.thornode/data/

echo "installing dependencies..."
kubectl exec -n "${NAME}" -it restore-external-thornode -- sh -c 'apk update && apk add aria2 pv zstd lz4'

echo "pulling snapshot..."
kubectl exec -n "${NAME}" -it restore-external-thornode -- aria2c \
  --split=16 --max-concurrent-downloads=16 --max-connection-per-server=16 \
  --continue --min-split-size=100M --check-certificate=true \
  --out="/root/${SNAP_FILE}" \
  "${DOWNLOAD_URLS[@]}"

echo "extracting snapshot..."
# shellcheck disable=SC2016
case "${FILE_EXT}" in
  tar.zst)
    kubectl exec -n "${NAME}" -it restore-external-thornode -- sh -c \
      'mkdir -p /root/.thornode && pv "/root/$1" | zstd -d | tar xf - -C /root/.thornode/' \
      _ "${SNAP_FILE}"
    ;;
  tar.lz4)
    kubectl exec -n "${NAME}" -it restore-external-thornode -- sh -c \
      'mkdir -p /root/.thornode && pv "/root/$1" | lz4 -d | tar xf - -C /root/.thornode/' \
      _ "${SNAP_FILE}"
    ;;
  *)
    kubectl exec -n "${NAME}" -it restore-external-thornode -- sh -c \
      'mkdir -p /root/.thornode && pv "/root/$1" | tar xzf - -C /root/.thornode/' \
      _ "${SNAP_FILE}"
    ;;
esac

echo "removing compiled wasm cache..."
# the compiled module cache (data/wasm/cache) is machine-local and may be
# included in external snapshot archives - remove it so modules are recompiled
# locally from the stored code in data/wasm/state
kubectl exec -n "${NAME}" -it restore-external-thornode -- rm -rf /root/.thornode/data/wasm/cache

echo "restoring config and priv_validator_state.json..."
kubectl exec -n "${NAME}" -it restore-external-thornode -- sh -c \
  'if [ -d /root/config.bak ]; then
    rm -rf /root/.thornode/config
    mv /root/config.bak /root/.thornode/config
  fi
  mkdir -p /root/.thornode/data
  if [ -f /root/priv_validator_state.json.bak ]; then
    mv /root/priv_validator_state.json.bak /root/.thornode/data/priv_validator_state.json
  else
    echo "{\"height\":\"0\",\"round\":0,\"step\":0}" > /root/.thornode/data/priv_validator_state.json
  fi'

echo "removing snapshot..."
kubectl exec -n "${NAME}" -it restore-external-thornode -- rm -rf "/root/${SNAP_FILE}"

echo "cleaning up recover pod..."
kubectl -n "${NAME}" delete pod/restore-external-thornode

# start thornode
enable_cosmosfullnode thornode thornode
