#!/usr/bin/env bash

set -e

source ./scripts/core.sh

echo
echo "=> Select a Monitoring service to configure"
menu pagerduty-and-deadman pagerduty-and-deadman pagerduty-only
SERVICE=$MENU_SELECTED

# The block goes into the operator's local values file, not the tracked
# prometheus/values.yaml, so make update can still pull. A second top-level
# alertmanager key in that file would silently replace the first (the later
# key wins), so refuse rather than append to a file that already has one.
local_values=prometheus/values.local.yaml
if [[ -f ${local_values} ]] && grep -q '^alertmanager:' "${local_values}"; then
  die "${local_values} already sets alertmanager: add the PagerDuty block there by hand (see docs/Alerting.md)"
fi

line_num=$(grep -ni pager prometheus/values.yaml | grep -i dead | grep -vi slack | cut -d: -f1)
((line_num++))
sed -n "$line_num,/^$/p" prometheus/values.yaml >prometheus/tmp.yaml
# An earlier make set-monitoring inserted the block, uncommented, into the
# tracked file right after that blank line, so the extraction above then finds
# nothing. Stop rather than write an empty block and report success.
if ! grep -q '^# alertmanager:' prometheus/tmp.yaml; then
  rm -f prometheus/tmp.yaml
  die "prometheus/values.yaml no longer holds the commented alertmanager block, probably from an earlier make set-monitoring. Move that block into ${local_values}, then run: git checkout prometheus/values.yaml"
fi
sed -i "s/^# //" prometheus/tmp.yaml

echo
read -r -p "Insert the PagerDuty key: " pager_key
sed -i "s/\"XXX Insert PagerDuty Integration Key here XXX\"/$pager_key/" prometheus/tmp.yaml

if [ "$SERVICE" = "pagerduty-and-deadman" ]; then
  read -r -p 'Insert the Dead Mans Snitch URL: ' deadman_url
  deadman_url_esc=$(echo "$deadman_url" | sed -e 's/[/]/\\\//g')
  sed -i "s/\"XXX Insert Dead Man's Snitch URL here XXX\"/$deadman_url_esc/" prometheus/tmp.yaml
else
  sed -i "/webhook_configs/ s?^?#?" ./prometheus/tmp.yaml
  sed -i "/url/ s?^?#?" ./prometheus/tmp.yaml
fi

# Until the redeploy has run, a declined prompt (here or at install-prometheus's
# diff) or a failure puts the local values file back as it was, so it doesn't
# keep a block the operator never accepted. Helm records a new release revision
# before it applies anything, so a changed revision means the cluster may
# already run the new configuration (a --wait timeout, or Ctrl-C during the
# wait): the local file is then kept, since it matches what was applied.
release_revision() {
  helm -n prometheus-system history prometheus --max 1 -o json 2>/dev/null | jq -r '.[0].revision // empty' 2>/dev/null || true
}
revision_before=$(release_revision)
local_backup=
if [[ -f ${local_values} ]]; then
  local_backup=$(mktemp)
  cp "${local_values}" "${local_backup}"
fi
restore_local_values() {
  local revision_now
  revision_now=$(release_revision)
  if [[ ${revision_now} != "${revision_before}" ]]; then
    [[ -z ${local_backup} ]] || rm -f "${local_backup}"
    warn "The Prometheus release was updated but the install did not finish: keeping ${local_values}, which matches what was applied"
    return
  fi
  if [[ -n ${local_backup} ]]; then
    cp "${local_backup}" "${local_values}"
    rm -f "${local_backup}"
  else
    rm -f "${local_values}"
  fi
  echo "=> Not deployed: ${local_values} is unchanged" >&2
}
# An EXIT trap already set (menu.sh restores the cursor in one) still runs first.
prev_exit_trap=$(trap -p EXIT)
prev_exit_trap=$(pull_trap_command "${prev_exit_trap}")
# shellcheck disable=SC2064 # the earlier trap's command, expanded now
trap "${prev_exit_trap:+$prev_exit_trap; }restore_local_values" EXIT

cat prometheus/tmp.yaml >>"${local_values}"
rm prometheus/tmp.yaml
echo "=> Wrote the alertmanager configuration to ${local_values}"

echo
echo "The Prometheus stack will be redeployed with ${local_values}."
confirm

source ./scripts/install-prometheus.sh
if [[ -n ${prev_exit_trap} ]]; then
  # shellcheck disable=SC2064
  trap "${prev_exit_trap}" EXIT
else
  trap - EXIT
fi
[[ -z ${local_backup} ]] || rm -f "${local_backup}"
