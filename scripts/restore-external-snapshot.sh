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

  # Download tunables, validated before anything is changed on the node. Liquify
  # download URLs expire after 600s, so a window of 600s or more brings back the
  # HTTP 410 failure. Leading zeros are rejected (bash would read them as octal).
  REFRESH_SECS=${SNAPSHOT_URL_REFRESH_SECS:-480}
  MAX_STALL=${SNAPSHOT_MAX_STALLS:-10}
  [[ ${REFRESH_SECS} =~ ^[1-9][0-9]{1,2}$ && ${REFRESH_SECS} -ge 60 && ${REFRESH_SECS} -lt 600 ]] ||
    die "SNAPSHOT_URL_REFRESH_SECS must be an integer from 60 to 599 (Liquify URLs expire after 600s), got '${REFRESH_SECS}'"
  [[ ${MAX_STALL} =~ ^[1-9][0-9]{0,3}$ ]] ||
    die "SNAPSHOT_MAX_STALLS must be an integer from 1 to 9999, got '${MAX_STALL}'"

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

  # record the expected archive size so the download can be verified against the
  # API before extraction (guards against a truncated/partial archive)
  EXPECTED_SIZE=$(echo "${SNAPSHOTS_JSON}" | jq -r \
    --argjson h "${HEIGHT}" '.files[] | select(.block_height == $h) | .size_bytes' | head -n 1)
  [[ ${EXPECTED_SIZE} =~ ^[0-9]+$ ]] || EXPECTED_SIZE=""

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

  # trunk-ignore-end(shellcheck/SC2312)

  # extract_download_urls fills DOWNLOAD_URLS from a download-url API response,
  # for the selected region or for all regions as mirrors. It returns non-zero
  # when no URL is found or a URL is not HTTPS.
  extract_download_urls() {
    local u
    # trunk-ignore-begin(shellcheck/SC2312)
    if [[ ${SELECTED_REGION} == "${ALL_REGIONS}" ]]; then
      readarray -t DOWNLOAD_URLS < <(echo "$1" | jq -r '.urls | to_entries[].value')
    else
      readarray -t DOWNLOAD_URLS < <(echo "$1" | jq -r --arg r "${SELECTED_REGION}" '.urls[$r]')
    fi
    # trunk-ignore-end(shellcheck/SC2312)
    [[ ${#DOWNLOAD_URLS[@]} -gt 0 && -n ${DOWNLOAD_URLS[0]} ]] || return 1
    for u in "${DOWNLOAD_URLS[@]}"; do
      [[ ${u} =~ ^https:// ]] || return 1
    done
  }

  # trunk-ignore(shellcheck/SC2310)
  extract_download_urls "${DOWNLOAD_JSON}" ||
    die "Invalid download URL(s) from the API for region ${SELECTED_REGION} (each must be HTTPS): ${DOWNLOAD_URLS[*]%%\?*}"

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
# A failed run leaves its backups in place, and a re-run must not lose them.
# - config: an existing /root/config.bak is compared with the current config.
#   addrbook.json (rewritten while the node runs) and a nested config.bak/config
#   (left when the previous script was re-run) are ignored. If nothing else
#   differs, the backup is taken again. If anything else differs, the script
#   stops (exit 3): only the operator can tell which one is right.
# - priv_validator_state.json: the copy with the higher signed height is kept,
#   so a stale backup or a snapshot's own file can never lower it.
backup_rc=0
# shellcheck disable=SC2016
kubectl exec -n "${NAME}" -it restore-external-thornode -- sh -c \
  'if [ -d /root/config.bak ] && [ -d /root/.thornode/config ]; then
    d=$(diff -r -q /root/config.bak /root/.thornode/config |
      grep -v -e "addrbook.json" -e "^Only in /root/config.bak: config\$")
    if [ -n "$d" ]; then
      echo "$d"
      exit 3
    fi
    rm -rf /root/config.bak
    cp -a /root/.thornode/config /root/config.bak
  elif [ -d /root/.thornode/config ]; then
    cp -a /root/.thornode/config /root/config.bak
  elif [ -d /root/config.bak ]; then
    echo "   keeping /root/config.bak from an earlier run"
  fi
  pvs_height() {
    h=$(sed -n "s/.*\"height\" *: *\"\{0,1\}\([0-9]*\).*/\1/p" "$1" | head -n 1)
    echo "${h:-0}"
  }
  cur=/root/.thornode/data/priv_validator_state.json
  bak=/root/priv_validator_state.json.bak
  if [ -f "$cur" ]; then
    if [ ! -f "$bak" ] || [ "$(pvs_height "$cur")" -ge "$(pvs_height "$bak")" ]; then
      cp "$cur" "$bak"
    else
      echo "   keeping $bak from an earlier run (higher signed height)"
    fi
  fi' || backup_rc=$?
if [[ ${backup_rc} -eq 3 ]]; then
  die "/root/config.bak from an earlier run differs from /root/.thornode/config (see above). THORNode is stopped and the recover pod is running; the data directory is not cleared yet. Keep the right config as /root/config.bak (or remove it), then re-run 'make restore-external-snapshot'."
elif [[ ${backup_rc} -ne 0 ]]; then
  die "backing up config and priv_validator_state.json failed (exit ${backup_rc}). THORNode is stopped and the recover pod is running; the data directory is not cleared yet."
fi

echo "clearing existing data directory..."
kubectl exec -n "${NAME}" -it restore-external-thornode -- rm -rf /root/.thornode/data/

echo "installing dependencies..."
kubectl exec -n "${NAME}" -it restore-external-thornode -- sh -c 'apk update && apk add aria2 pv zstd lz4'

# snapshot_sh runs a POSIX sh snippet in the recover pod. In the snippet $1 is
# the download's file name and further arguments follow it. It returns the
# snippet's exit status, or non-zero when kubectl exec fails.
snapshot_sh() {
  local script=$1
  shift
  kubectl exec -n "${NAME}" restore-external-thornode -- sh -c "${script}" _ "${SNAP_FILE}" "$@"
}

# ask_yes asks a [y/N] question and succeeds only on "y". It answers no when
# TC_NO_CONFIRM is set or there is no input, so nothing is removed unattended.
ask_yes() {
  local ans=""
  [[ -z ${TC_NO_CONFIRM-} ]] || return 1
  read -r -p "$1 [y/N]: " ans || return 1
  [[ ${ans} == y ]]
}

# Downloads of other snapshots from earlier runs (complete or partial) only take
# space on the PVC: a partial resumes only when the same type and height is
# selected. List them and remove them only when the operator agrees.
# shellcheck disable=SC2016
# trunk-ignore(shellcheck/SC2310)
OTHER_DOWNLOADS=$(snapshot_sh 'for f in /root/*.tar.gz /root/*.tar.zst /root/*.tar.lz4 /root/*.aria2; do
  [ -e "$f" ] || continue
  case "$f" in "/root/$1" | "/root/$1.aria2") continue ;; esac
  echo "$f"
done') || OTHER_DOWNLOADS=""
if [[ -n ${OTHER_DOWNLOADS} ]]; then
  readarray -t other_files <<<"${OTHER_DOWNLOADS}"
  echo "=> Found downloads of other snapshots from earlier runs on the PVC:"
  # shellcheck disable=SC2016
  # trunk-ignore(shellcheck/SC2310)
  snapshot_sh 'shift; du -sh "$@"' "${other_files[@]}" | sed 's/^/   /' || true
  # trunk-ignore(shellcheck/SC2310)
  if ask_yes "=> Remove them?"; then
    # shellcheck disable=SC2016
    snapshot_sh 'shift; rm -f "$@"' "${other_files[@]}"
    echo "   removed"
  else
    echo "   kept"
  fi
fi

echo "pulling snapshot..."

# aria2c options shared by both providers
ARIA_OPTS=(
  --split=16 --max-concurrent-downloads=16 --max-connection-per-server=16
  --continue --min-split-size=100M --check-certificate=true
)

if [[ ${SNAPSHOT_PROVIDER} == "liquify" ]]; then
  # Liquify signs download URLs that expire after 600s (expiresInSeconds:600).
  # aria2c keeps opening new range requests against the original URL, so once it
  # expires every new segment returns HTTP 410 and a slow (>10 min) download
  # fails near the end - set -e then exits before extract, leaving the node
  # disabled with partial data, and a plain re-run fails the same way. Fix:
  # re-request a fresh signed URL for the SAME file id and resume from aria2c's
  # control file, capped below the TTL so URLs are refreshed before they expire.
  # Progress is what aria2c itself has marked complete in its control file
  # (pieces done x piece length), or growth of the allocated size (du -k). The
  # apparent size (wc -c) is not used: with --split=16 each segment is written
  # at its own offset, so it jumps to the furthest offset written.
  # --file-allocation=none keeps the allocated size in step with the data.
  # Completion comes from aria2c (exit 0 and its .aria2 control file removed);
  # the apparent size is compared with the API size_bytes only at the end.
  # Tunables (validated at the top): SNAPSHOT_URL_REFRESH_SECS, SNAPSHOT_MAX_STALLS.
  RESUME_HINT="Re-run 'make restore-external-snapshot' and select type ${SNAP_TYPE}, height ${HEIGHT} to resume"

  # snapshot_file_size prints the apparent byte size of the download (0 when the
  # file is absent). Use it only for the final check against size_bytes.
  snapshot_file_size() {
    # shellcheck disable=SC2016
    snapshot_sh 'wc -c <"/root/$1" 2>/dev/null || echo 0' | tr -dc '0-9'
  }

  # ARIA2_CTL_AWK reads `od -An -v -tu1` of an aria2 control file (format
  # version 1, big-endian) and prints "<KiB complete> <total bytes>": the set
  # bits of the piece bitfield times the piece length, and the length of the
  # file the control file belongs to. It prints "0 0" for any other format, so
  # progress then falls back to the allocated size.
  # shellcheck disable=SC2016
  ARIA2_CTL_AWK='
    { for (i = 1; i <= NF; i++) b[n++] = $i }
    function be32(o) { return ((b[o] * 256 + b[o + 1]) * 256 + b[o + 2]) * 256 + b[o + 3] }
    END {
      if (n < 34 || b[0] != 0 || b[1] != 1) { print "0 0"; exit }
      o = 10 + be32(6)
      plen = be32(o)
      total = be32(o + 4) * 4294967296 + be32(o + 8)
      o += 20
      bl = be32(o)
      o += 4
      c = 0
      for (i = o; i < o + bl && i < n; i++) {
        v = b[i]
        while (v > 0) { c += v % 2; v = int(v / 2) }
      }
      printf "%.0f %.0f\n", c * plen / 1024, total
    }'

  # snapshot_progress prints "<KiB complete per aria2c> <KiB allocated>" for the
  # download (0 for what does not exist yet). It returns non-zero when the pod
  # cannot be queried, so an exec error never reads as progress.
  snapshot_progress() {
    local out
    # shellcheck disable=SC2016
    # trunk-ignore(shellcheck/SC2310)
    out=$(snapshot_sh '
      f=/root/$1
      a=0
      if [ -f "$f.aria2" ]; then
        a=$(od -An -v -tu1 "$f.aria2" | awk "$2" | cut -d" " -f1)
      fi
      d=$(du -k "$f" 2>/dev/null | cut -f1)
      echo "${a:-0} ${d:-0}"
    ' "${ARIA2_CTL_AWK}") || return 1
    [[ ${out} =~ ^[0-9]+\ [0-9]+$ ]] || return 1
    echo "${out}"
  }

  # snapshot_control_file_gone succeeds only when aria2c's control file
  # (<file>.aria2) is absent. aria2c removes it only when every piece is
  # downloaded. A failed kubectl exec also returns non-zero, so the check fails
  # closed.
  snapshot_control_file_gone() {
    # shellcheck disable=SC2016
    snapshot_sh 'test ! -e "/root/$1.aria2"'
  }

  # refresh_download_urls re-mints signed URLs for FILE_ID, honoring the region
  # choice made above, and replaces DOWNLOAD_URLS. Returns non-zero on failure.
  refresh_download_urls() {
    local json
    json=$(curl -sf -X POST "${API_BASE}/files/${FILE_ID}/download-url") || return 1
    extract_download_urls "${json}"
  }

  # The file name holds only the height, so a download left by an earlier run
  # can be another archive (for example the other snapshot type at the same
  # height), which aria2c cannot resume. Our own partials always have a control
  # file whose total length is the API size_bytes. As for the other downloads
  # above, the file is removed only when the operator agrees.
  # shellcheck disable=SC2016
  # trunk-ignore(shellcheck/SC2310)
  existing=$(snapshot_sh '
    f=/root/$1
    t=-1
    s=-1
    if [ -f "$f.aria2" ]; then
      t=$(od -An -v -tu1 "$f.aria2" | awk "$2" | cut -d" " -f2)
    fi
    if [ -f "$f" ]; then
      s=$(wc -c <"$f")
    fi
    echo "${t:--1} ${s:--1}"
  ' "${ARIA2_CTL_AWK}") || existing=""
  if [[ ${existing} =~ ^(-1|[0-9]+)\ (-1|[0-9]+)$ ]]; then
    read -r ctl_total file_size <<<"${existing}"
    same_name_issue=""
    if [[ -n ${EXPECTED_SIZE} ]]; then
      if [[ ${ctl_total} -gt 0 && ${ctl_total} -ne ${EXPECTED_SIZE} ]] ||
        [[ ${ctl_total} -eq -1 && ${file_size} -ge 0 && ${file_size} -ne ${EXPECTED_SIZE} ]]; then
        same_name_issue="belongs to another archive (not ${EXPECTED_SIZE} bytes, for example the other snapshot type at this height)"
      fi
    elif [[ ${ctl_total} -eq -1 && ${file_size} -ge 0 ]]; then
      same_name_issue="cannot be checked against this snapshot (the API gave no size_bytes)"
    fi
    if [[ -n ${same_name_issue} ]]; then
      echo "=> /root/${SNAP_FILE} from an earlier run ${same_name_issue}."
      # trunk-ignore(shellcheck/SC2310)
      if ask_yes "=> Remove it and download again?"; then
        # shellcheck disable=SC2016
        snapshot_sh 'rm -f "/root/$1" "/root/$1.aria2"'
        echo "   removed"
      elif [[ -n ${EXPECTED_SIZE} ]]; then
        die "kept /root/${SNAP_FILE}; it cannot be resumed as type ${SNAP_TYPE}. THORNode stays stopped and its data directory is cleared; the recover pod is left in place. Re-run and select the snapshot type it belongs to, or remove it."
      else
        die "kept /root/${SNAP_FILE}; without size_bytes the script cannot check it, and the final size check would be skipped. THORNode stays stopped and its data directory is cleared; the recover pod is left in place. Re-run and remove it to download again."
      fi
    fi
  fi

  stall=0
  refresh_fail=0
  rc=1
  while true; do
    # fetch fresh URLs every attempt (incl. the first) so pieces are never
    # requested against a near-expired URL. API failures have their own budget
    # and a 30s pause, so a short API outage does not end a long download.
    # trunk-ignore(shellcheck/SC2310)
    if ! refresh_download_urls; then
      refresh_fail=$((refresh_fail + 1))
      echo "   failed to refresh download URL(s) (${refresh_fail}/${MAX_STALL})"
      [[ ${refresh_fail} -ge ${MAX_STALL} ]] && break
      echo "   retrying in 30s..."
      sleep 30
      continue
    fi
    refresh_fail=0

    # trunk-ignore(shellcheck/SC2310)
    before=$(snapshot_progress) || before=""
    rc=0
    # busybox `timeout SECS` (v1.34) sends SIGTERM; aria2c saves its control file
    # and exits non-zero, and the next attempt resumes from it. A Ctrl-C reaches
    # the whole foreground group through the -t terminal; the INT trap turns it
    # into exit 130 so the loop stops instead of resuming. An aria2c left
    # running by a dropped exec session would write the same file, so it is
    # stopped first (SIGTERM saves its control file; SIGKILL after 30s).
    # Inner shell is the pod's POSIX sh.
    # shellcheck disable=SC2016
    kubectl exec -n "${NAME}" -it restore-external-thornode -- sh -c '
      trap "exit 130" INT
      if pkill -x aria2c; then
        i=0
        while pgrep -x aria2c >/dev/null && [ "$i" -lt 30 ]; do
          sleep 1
          i=$((i + 1))
        done
        pkill -9 -x aria2c || true
      fi
      tmo=$1
      out=$2
      shift 2
      timeout "$tmo" aria2c --file-allocation=none --allow-overwrite=true \
        --out="/root/${out}" "$@"
    ' _ "${REFRESH_SECS}" "${SNAP_FILE}" "${ARIA_OPTS[@]}" "${DOWNLOAD_URLS[@]}" || rc=$?

    # aria2c exit 0 = archive complete.
    [[ ${rc} -eq 0 ]] && break
    if [[ ${rc} -eq 130 ]]; then
      die "download interrupted. THORNode stays stopped and its data directory is cleared; the recover pod and partial file are left in place. ${RESUME_HINT}."
    fi

    # trunk-ignore(shellcheck/SC2310)
    after=$(snapshot_progress) || after=""
    # rc 3 (resource-not-found = the 410) and 7 (unfinished / SIGTERM) are the
    # expected "resume needed" codes. A run that completed pieces or wrote data
    # is healthy and does not use the stall budget; only consecutive runs
    # without progress count. A run whose progress could not be measured counts
    # as a stall.
    progressed=0
    if [[ -n ${before} && -n ${after} ]]; then
      read -r before_done before_disk <<<"${before}"
      read -r after_done after_disk <<<"${after}"
      if [[ ${after_done} -gt ${before_done} || ${after_disk} -gt ${before_disk} ]]; then
        progressed=1
      fi
    fi
    if [[ ${progressed} -eq 1 ]]; then
      stall=0
      echo "   progress: ${after_done} KiB complete, ${after_disk} KiB on disk; refreshing URL and resuming..."
    else
      stall=$((stall + 1))
      echo "   no measured progress (aria2c rc=${rc}) (${stall}/${MAX_STALL})"
      [[ ${stall} -ge ${MAX_STALL} ]] && break
      # a pause makes the budget cover time, not only fast failures (for
      # example a download host that refuses connections for a minute)
      echo "   refreshing URL and resuming in 30s..."
      sleep 30
    fi
  done

  # verify completion + API size BEFORE extract; on failure leave the recover
  # pod and partial file in place so the operator can resume with a re-run.
  if [[ ${rc} -ne 0 ]]; then
    # trunk-ignore(shellcheck/SC2310)
    state=$(snapshot_progress) || state="unknown unknown"
    read -r done_kib disk_kib <<<"${state}"
    die "snapshot download did not complete (${done_kib} KiB complete, ${disk_kib} KiB on disk${EXPECTED_SIZE:+, API size ${EXPECTED_SIZE} bytes}). THORNode stays stopped and its data directory is cleared; the recover pod and partial file are left in place. ${RESUME_HINT}, or check the snapshot API/link."
  fi
  # trunk-ignore(shellcheck/SC2310)
  if ! snapshot_control_file_gone; then
    die "aria2c exited 0 but its control file /root/${SNAP_FILE}.aria2 is still present (or the pod check failed), so pieces may be missing. Not extracting. THORNode stays stopped; the recover pod and partial file are left in place. ${RESUME_HINT}."
  fi
  final_size=$(snapshot_file_size)
  if [[ -z ${EXPECTED_SIZE} ]]; then
    echo "=> download complete (${final_size} bytes); the API gave no size_bytes, so the size check was skipped"
  elif [[ ${final_size} -ne ${EXPECTED_SIZE} ]]; then
    die "snapshot size mismatch: downloaded ${final_size} bytes but API size_bytes is ${EXPECTED_SIZE}. Not extracting. THORNode stays stopped; recover pod and partial file left in place."
  else
    echo "=> download verified (${final_size} bytes, matches the API size)"
  fi
else
  # S3/XML provider URLs do not expire, so the original single-shot download
  # (resumable with --continue) is sufficient.
  kubectl exec -n "${NAME}" -it restore-external-thornode -- aria2c \
    "${ARIA_OPTS[@]}" --out="/root/${SNAP_FILE}" "${DOWNLOAD_URLS[@]}"
fi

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
