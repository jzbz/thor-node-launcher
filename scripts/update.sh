#!/usr/bin/env bash

set -e

source ./scripts/core.sh

get_node_info

if ! node_exists; then
  die "No existing THORNode found, make sure this is the correct name"
fi

source ./scripts/install.sh

echo
echo "=> Waiting for THORNode daemon to be ready"
while [[ $(kubectl get pod -n "$NAME" thornode-0 -o 'jsonpath={..status.conditions[?(@.type=="Ready")].status}' || true) != "True" ]]; do
  sleep 1
done

# The pod reports Ready while the node is still catching up, and set-version
# signed against a catching-up node is rejected (the signer reads a stale
# account number from the local node), so nodes that send set-version wait
# for catching_up=false first. Fullnodes send nothing and skip the wait.
# The pod is not restarted for a scripts-only change, so its scripts volume
# can lag the upgrade by a minute or so; the wait also covers that, so
# set-version is not refused for running the pre-upgrade scripts.
# The wait is bounded, and a status line is printed every minute, so a probe
# that can never succeed (exec denied, container renamed, pod gone) fails
# with its error instead of looking like a slow sync. Override the deadline
# with TC_CATCHUP_TIMEOUT (seconds) for a long catch-up.
wait_for_catchup() {
  local timeout=${TC_CATCHUP_TIMEOUT:-1800}
  local start=$SECONDS next_report=$((SECONDS + 60))
  local probe probe_err probe_msg catching_up state elapsed
  echo "=> Waiting for THORNode daemon to catch up (timeout ${timeout}s)"
  probe_err=$(mktemp)
  while :; do
    # $THORNODE_SERVICE_PORT_RPC must expand inside the pod, not locally.
    # shellcheck disable=SC2016
    if probe=$(kubectl exec --request-timeout=30s -n "$NAME" -c node thornode-0 -- sh -c 'test -x /kube-scripts/broadcast.sh || { echo "scripts volume not refreshed yet (no /kube-scripts/broadcast.sh)" >&2; exit 1; }; curl -sf -m 10 "http://localhost:$THORNODE_SERVICE_PORT_RPC/status"' 2>"$probe_err") &&
      catching_up=$(jq -er '.result.sync_info.catching_up | select(type == "boolean") | tostring' <<<"$probe" 2>/dev/null); then
      [[ $catching_up == "false" ]] && break
      state="catching up, at block $(jq -r '.result.sync_info.latest_block_height' <<<"$probe")"
    else
      probe_msg=$(head -n 1 "$probe_err")
      state="status probe failed: ${probe_msg:-unexpected /status response}"
    fi
    elapsed=$((SECONDS - start))
    if [[ $elapsed -ge $timeout ]]; then
      rm -f "$probe_err"
      die "THORNode not ready to sign after ${elapsed}s ($state). set-version was NOT sent; run 'make set-version' once the node is synced."
    fi
    if [[ $SECONDS -ge $next_report ]]; then
      echo "   ${elapsed}s: $state"
      next_report=$((SECONDS + 60))
    fi
    sleep 5
  done
  rm -f "$probe_err"
}

if [ "$TYPE" != "fullnode" ]; then
  echo
  wait_for_catchup
  echo
  # Same as set-version.sh, except that a transaction accepted but not yet in
  # a block (exit 2) only warns: the deploy itself succeeded, and during a
  # chain halt no block can confirm it until the chain resumes.
  echo "=> Setting THORNode version"
  rc=0
  # thornode_tx handles its own failures; the || only captures the exit code.
  # trunk-ignore(shellcheck/SC2310)
  thornode_tx /kube-scripts/set-version.sh || rc=$?
  case $rc in
    0) echo "THORNode version updated (confirmed on-chain)" ;;
    2) warn "set-version was accepted but is not confirmed yet (see above). The update itself succeeded; check an explorer for the txhash, and run 'make set-version' only if it never lands." ;;
    *) exit "$rc" ;;
  esac

  display_status
fi
