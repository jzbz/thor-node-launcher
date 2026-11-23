#!/usr/bin/env bash
# Per-node registry pull tokens for a private THORNode release, run by the
# THORChain team (not by operators). See docs/Private-Image-Pull.md.
#
#   pull-tokens.sh mirror  <net> <release> <thornode image@sha256> [<bifrost image@sha256>]
#   pull-tokens.sh issue   <net> <release> <expires YYYY-MM-DD> [--replace]
#   pull-tokens.sh list    <net> [<release>]
#   pull-tokens.sh revoke  <net> <release> [<node address>]
#   pull-tokens.sh revoke  <net> --all
#   pull-tokens.sh publish <net> <release> <thornode sha256> [<bifrost sha256>] [--coordinated]
#   pull-tokens.sh cleanup <net> <release>
#   pull-tokens.sh unlock  <net>
#
# mirror copies the release image (by digest) into the net's release-pull project, a private
# project that holds nothing but the release in flight, so a token can read that release and
# nothing else: thorchain/thornode-release-pull for mainnet, thorchain/thornode-release-pull-<net>
# otherwise, so a stagenet token cannot read mainnet.
# issue creates one read_registry deploy token per Active node on that project, seals it to the
# node's pub_key_set.secp256k1 with pullkey, and writes pull-tokens/<net>/<release>/<node
# address>.enc for the node-launcher MR, with <node address>.id next to it: the id of the token
# sealed in it (not a secret). Standby nodes get no token: they use the public image.
# The plaintext token only exists in this process: it never reaches disk, arguments or output.
# publish is the public flip, which also opens the release to Standby nodes and fullnodes. For a
# coordinated upgrade (--coordinated) it runs at H-2h, and refuses earlier than
# COORDINATED_SLACK_MIN minutes before that; for a patch release it refuses until more than half
# of the Active nodes report the release.
# mirror and issue lock the project while they run, from any checkout: one at a time. unlock
# removes the lock a killed run left.
#
# Environment: THORNODE_API (the Liquify mainnet API by default; required for other nets) and
# THORNODE_API_CHECK, a second, independent API that must list the same nodes and keys
# (PULL_TOKENS_SINGLE_SOURCE=1 skips that check), PULL_TOKENS_STATE (where mirror remembers the
# revocations it asked about), PUBLIC_REPO
# (registry.gitlab.com/thorchain/thornode), GLAB (glab), PULLKEY (built from ci/images/pullkey
# when unset), PULL_TOKENS_YES=1 to skip confirmations. Needs glab (authenticated, Maintainer
# on the project, whose Repository and CI/CD must be on for the lock), jq, curl, crane
# (mirror/publish) and go (when PULLKEY is unset).
# shellcheck disable=SC2310,SC2312 # failures that matter are checked explicitly (|| die)
set -euo pipefail
# Shell tracing (bash -x) would print the plaintext tokens.
if [[ $- == *x* ]]; then
  set +x
  echo "pull-tokens: tracing is switched off: it would print the tokens" >&2
fi

# This script's path, for usage, before the cd below breaks a relative $0.
SELF=$(CDPATH='' cd -- "$(dirname -- "$0")" >/dev/null && pwd)/$(basename -- "$0")
cd "$(dirname "$0")/.."

PULL_PROJECT=
PULL_REGISTRY=registry.gitlab.com
PUBLIC_REPO=${PUBLIC_REPO:-registry.gitlab.com/thorchain/thornode}
GLAB=${GLAB:-glab}
MIN_DAYS=30 # far past the upgrade height: nodes that have not updated since the flip still pull
MAX_DAYS=60
ADDRESS_RE=
PUB_HRP=
CHAIN_ID=

die() {
  echo "pull-tokens: $*" >&2
  exit 1
}

say() {
  echo "=> $*" >&2
}

confirm() {
  [[ ${PULL_TOKENS_YES-} == 1 ]] && return
  local answer
  read -r -p "$* [y/N] " answer </dev/tty
  [[ $answer == [yY] ]] || die "aborted"
}

# A question PULL_TOKENS_YES never answers: a person has to know.
confirm_always() {
  local answer
  read -r -p "$* [y/N] " answer </dev/tty || die "aborted: this needs an answer from a terminal"
  [[ $answer == [yY] ]] || die "aborted"
}

# ask_always <question>: yes only when a person answers y at a terminal. PULL_TOKENS_YES never
# answers it, and without a terminal the answer is no.
ask_always() {
  local answer=''
  if (: </dev/tty) 2>/dev/null; then
    read -r -p "$* [y/N] " answer </dev/tty || answer=''
  fi
  [[ $answer == [yY] ]]
}

need() {
  local tool
  for tool in "$@"; do
    command -v "$tool" >/dev/null 2>&1 || die "$tool is required"
  done
}

# Everything that ties a net's tokens to that net: its project, address and key prefixes, and
# chain id (as in thornode/values.yaml chainID).
check_net() {
  local prefix
  case ${1-} in
    mainnet) prefix=thor PULL_PROJECT=thorchain/thornode-release-pull ;;
    stagenet) prefix=sthor PULL_PROJECT=thorchain/thornode-release-pull-stagenet ;;
    chainnet) prefix=cthor PULL_PROJECT=thorchain/thornode-release-pull-chainnet ;;
    *) die "net must be mainnet, stagenet or chainnet" ;;
  esac
  ADDRESS_RE="${prefix}1[02-9ac-hj-np-z]{38}"
  PUB_HRP="${prefix}pub"
  CHAIN_ID=$(sed -n "/^chainID:/,/^[^ ]/s/^  $1: *//p" thornode/values.yaml)
  [[ -n $CHAIN_ID ]] || die "no chainID for $1 in thornode/values.yaml"
}

check_net_release() {
  check_net "${1-}"
  [[ ${2-} =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[a-z0-9.]+)?$ ]] || die "release must look like 3.22.0 or 3.22.0-rc1"
}

project_id() {
  jq -rn --arg p "$PULL_PROJECT" '$p|@uri'
}

# Tags are <net>-<release> for thornode and <net>-<release>-bifrost when bifrost differs (it
# must then report <release> too: check-thornode-images.sh checks the version against the tag).
image_tag() {
  echo "$1-$2"
}

# Token names are pull-<net>-<release>-<node address>. Match them exactly: a prefix match
# would mix up 3.22.0 and 3.22.0-rc1. token_regex <net> <release> [<node address>]
token_name() {
  echo "pull-$1-$2-$3"
}
token_regex() {
  local release=${2//./\\.}
  echo "^pull-$1-$release-${3:-$ADDRESS_RE}\$"
}

api() {
  "$GLAB" api "$@"
}

# One mirror or issue at a time per project, from any checkout: the one running holds the
# project's CI/CD variable PULL_TOKENS_LOCK, which GitLab creates only once. Their checks after
# acting cannot catch everything: a mirror whose copy lands after an issue run of another
# release has checked the tags would give that run's tokens this release. revoke and cleanup
# only take access away: they never wait for it.
LOCK_KEY=PULL_TOKENS_LOCK
LOCK=
LOCK_NET=

# The lock is the variable of environment scope "*" (GitLab keys a variable by both).
LOCK_PATH="variables/$LOCK_KEY?filter%5Benvironment_scope%5D=%2A"

# lock_value: who holds the lock, empty when no run does. Fails when GitLab cannot say.
lock_value() {
  api --paginate "projects/$(project_id)/variables?per_page=100" |
    jq -r --arg k "$LOCK_KEY" '.[] | select(.key == $k and .environment_scope == "*") | .value'
}

# lock_project <command> <net>: dies when another run holds the lock.
lock_project() {
  local value held why=''
  value="$1 since $(date -u +%FT%TZ) on $(uname -n) (pid $$)"
  LOCK_NET=$2
  # Set before the request: a run stopped while GitLab creates the variable still removes it.
  # unlock_project removes only a lock that holds this value.
  LOCK=$value
  # A second try when no run holds it: the one that did may have just finished.
  for _ in 1 2; do
    api -X POST "projects/$(project_id)/variables" -f key="$LOCK_KEY" -f value="$value" --silent >/dev/null 2>&1 && return
    if ! held=$(lock_value); then
      why=": cannot read its CI/CD variables"
      break
    fi
    [[ $held != "$value" ]] || return 0 # created, though the answer was lost
    if [[ -n $held ]]; then
      LOCK=
      die "another run is changing $PULL_PROJECT ($held): run again once it is done. A run that was killed leaves the lock: ./scripts/pull-tokens.sh unlock $2"
    fi
  done
  # Unread, GitLab may have created it (the answer lost): on exit, the run tries to remove it.
  [[ -n $why ]] || LOCK=
  die "cannot lock $PULL_PROJECT with its CI/CD variable $LOCK_KEY$why (it needs Maintainer, with Repository and CI/CD on)"
}

# unlock_project: removes the lock this run holds, and only that one (unlock may have handed it
# on). Never fails: it runs on exit.
unlock_project() {
  local held=''
  [[ -n $LOCK ]] || return 0
  if held=$(lock_value 2>/dev/null) && [[ $held != "$LOCK" ]]; then
    LOCK=
    return 0
  fi
  if [[ $held == "$LOCK" ]] && api -X DELETE "projects/$(project_id)/$LOCK_PATH" --silent >/dev/null 2>&1; then
    LOCK=
    return 0
  fi
  echo "pull-tokens: cannot remove the lock of $PULL_PROJECT: ./scripts/pull-tokens.sh unlock $LOCK_NET" >&2
  LOCK=
  return 0
}

WORKDIR=
on_exit() {
  # A second signal must not cut the unlock short: bash runs this once.
  trap '' HUP INT TERM
  [[ -z $WORKDIR ]] || rm -rf "$WORKDIR" || true
  unlock_project
}

# A signal ends the run through on_exit, which removes the lock (bash would otherwise exit 0
# after it on SIGINT).
signals_exit() {
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
}

# Active (not revoked, not expired) deploy tokens on PULL_PROJECT whose name matches regex $1.
active_tokens() {
  api --paginate "projects/$(project_id)/deploy_tokens?active=true&per_page=100" |
    jq -c --arg re "$1" '.[] | select(.name | test($re)) | {id, name, expires_at}'
}

# pull_groups: the groups PULL_PROJECT is in, outermost first, one per line.
pull_groups() {
  local namespace group='' part
  namespace=$(api "projects/$(project_id)" | jq -r .namespace.full_path) || return 1
  for part in ${namespace//\// }; do
    group=${group:+$group/}$part
    echo "$group"
  done
}

# refuse_others <message>: dies. GitLab may not say when the tokens named were revoked (it deletes
# a deploy token revoked through the API), so mirror asks once they are gone. Each refusal has its
# own id, which mirror answers with a line of its own.
refuse_others() {
  local state
  state=$(state_file)
  mkdir -p "$(dirname "$state")"
  echo "refused $PULL_PROJECT $(date -u +%s)-$$-$RANDOM$RANDOM" >>"$state"
  die "$*"
}

# The project must be private, and nothing but our pull tokens may read it.
check_pull_project() {
  local visibility others
  visibility=$(api "projects/$(project_id)" | jq -r .visibility) || die "cannot read $PULL_PROJECT"
  [[ $visibility == private ]] || die "$PULL_PROJECT is $visibility: it must be private"
  others=$(active_tokens '.' | jq -r 'select(.name | startswith("pull-") | not) | .name')
  [[ -z $others ]] || refuse_others "$PULL_PROJECT has other deploy tokens ($(tr '\n' ' ' <<<"$others")): revoke them"
  others=$(api --paginate "projects/$(project_id)/access_tokens?state=active&per_page=100" | jq -r '.[] | select(.active) | .name')
  [[ -z $others ]] || refuse_others "$PULL_PROJECT has project access tokens ($(tr '\n' ' ' <<<"$others")): revoke them"
  # Group deploy and access tokens can read every project of the group and its subgroups.
  local group groups id
  groups=$(pull_groups) || die "cannot read the groups of $PULL_PROJECT"
  for group in $groups; do
    id=$(jq -rn --arg g "$group" '$g|@uri')
    if others=$(api --paginate "groups/$id/deploy_tokens?active=true&per_page=100" 2>/dev/null); then
      others=$(jq -r '.[] | select(.scopes | index("read_registry")) | .name' <<<"$others")
      [[ -z $others ]] || refuse_others "group $group has deploy tokens that read every registry in it ($(tr '\n' ' ' <<<"$others")): revoke them"
    else
      say "WARNING: cannot list the deploy tokens of group $group: check them by hand"
    fi
    # read_api and api read registries too (GitLab maps them to read_container_image).
    if others=$(api --paginate "groups/$id/access_tokens?per_page=100" 2>/dev/null); then
      others=$(jq -r '.[] | select(.active and any((.scopes // [])[]; . == "api" or . == "read_api" or . == "read_registry")) | .name' <<<"$others")
      [[ -z $others ]] || refuse_others "group $group has access tokens that read every registry in it ($(tr '\n' ' ' <<<"$others")): revoke them"
    else
      say "WARNING: cannot list the access tokens of group $group (needs Owner): check them by hand"
    fi
  done
  say "members who can read $PULL_PROJECT:"
  api --paginate "projects/$(project_id)/members/all?per_page=100" |
    jq -r '.[] | "     \(.username) (access level \(.access_level))"' >&2
}

registry_tags() {
  api --paginate "projects/$(project_id)/registry/repositories?tags=true&per_page=100" |
    jq -r '.[] | .id as $repo | .path as $path | (.tags // [])[] | "\($repo) \($path) \(.name)"'
}

digest_of() {
  local image=$1
  [[ $image =~ @(sha256:[0-9a-f]{64})$ ]] || die "$image must be pinned by @sha256 digest"
  echo "${BASH_REMATCH[1]}"
}

copy_image() {
  local src=$1 dst=$2 want got
  want=$(digest_of "$src")
  crane copy "$src" "$dst" >&2 || die "cannot copy $src to $dst"
  got=$(tag_digest "$dst") || die "cannot read the digest of $dst"
  [[ $got == "$want" ]] || die "$dst has digest $got, not $want"
}

# The release-pull project's tags, one "<repository id> <path> <tag>" per line. Dies when the
# listing fails, rather than passing as "no tags".
list_tags() {
  local tags
  tags=$(registry_tags) || die "cannot list the tags of $PULL_PROJECT"
  printf '%s\n' "$tags"
}

# release_only <tag> <list_tags lines>: the project holds <tag>, and no tag but it and
# <tag>-bifrost.
release_only() {
  local tags
  tags=$(awk '{print $3}' <<<"$2")
  grep -Fqx -- "$1" <<<"$tags" && ! grep -Fvqx -e "$1" -e "$1-bifrost" <<<"$tags"
}

# delete_tags keep <tag>...: delete every other tag; delete_tags only <tag>...: delete these.
delete_tags() {
  local mode=$1 line repo path tag listed lines=()
  shift
  listed=$(list_tags)
  while IFS= read -r line; do
    [[ -n $line ]] && lines+=("$line")
  done <<<"$listed"
  for line in ${lines[@]+"${lines[@]}"}; do
    read -r repo path tag <<<"$line"
    if [[ $mode == keep ]]; then
      [[ " $* " == *" $tag "* ]] && continue
    else
      [[ " $* " == *" $tag "* ]] || continue
    fi
    confirm "Delete $path:$tag from $PULL_PROJECT?"
    api -X DELETE "projects/$(project_id)/registry/repositories/$repo/tags/$tag" --silent
  done
}

# state_file: where mirror remembers revocations, the ones it asked about and the ones made here.
# Runs only append to it, one line per write: rewriting it could lose a line that another run
# (another net, too) appends meanwhile, and with it the wait after a revocation.
state_file() {
  echo "${PULL_TOKENS_STATE:-${XDG_STATE_HOME:-$HOME/.local/state}/node-launcher/pull-tokens-revocations}"
}

# record_deleted <state file> <id> <name>: a revocation time, for mirror.
record_deleted() {
  echo "deleted $PULL_PROJECT $2 $(date -u +%s) $3" >>"$1"
}

# delete_token <id> <name>: revokes a deploy token. GitLab deletes it, so its list no longer
# shows it: mirror times the revocation from the state file. The token works until GitLab acts
# on the request, however long that takes, so the time goes there before the request, again
# when the run is stopped during it, and again once GitLab answers. A failed request may have
# deleted it too (one that did not leaves the token live, which mirror refuses anyway).
delete_token() {
  local state rc=0
  state=$(state_file)
  mkdir -p "$(dirname "$state")"
  record_deleted "$state" "$1" "$2"
  local record sig
  record="record_deleted $(printf '%q ' "$state" "$1" "$2")"
  for sig in HUP:129 INT:130 TERM:143; do
    # shellcheck disable=SC2064 # this call's values
    trap "$record; exit ${sig#*:}" "${sig%:*}"
  done
  # shellcheck disable=SC2310 # its status is returned after the last record
  api -X DELETE "projects/$(project_id)/deploy_tokens/$1" --silent || rc=$?
  signals_exit
  record_deleted "$state" "$1" "$2"
  [[ $rc -eq 0 ]] || say "revoking deploy token $1 ($2) failed: list shows whether it is still live"
  return "$rc"
}

# tag_digest <image:tag>: prints its digest. Status 1 when the tag does not exist, 2 when it
# cannot be read: a check must not take a registry error for a missing tag. The digest is
# crane's stdout alone: it can warn on stderr and still succeed (a HEAD request that fell back
# to GET), and a failure says on stderr whether the tag is missing.
tag_digest() {
  local out err errfile rc=0
  errfile=$(mktemp) || return 2
  out=$(crane digest "$1" 2>"$errfile") || rc=$?
  err=$(<"$errfile")
  rm -f "$errfile"
  if [[ $rc -eq 0 ]]; then
    [[ $out =~ ^sha256:[0-9a-f]{64}$ ]] && printf '%s\n' "$out" && return 0
    printf 'crane digest %s printed no digest: %s\n' "$1" "$out" >&2
    return 2
  fi
  [[ $err == *MANIFEST_UNKNOWN* || $err == *NAME_UNKNOWN* ]] && return 1
  printf '%s\n' "$err" >&2
  return 2
}

# A node's token is its .enc file and the .id file next to it, which names the token sealed in
# the .enc (not a secret).
SEALED_EXTS=(enc id)

# drop_sealed <dir> <node address>: remove a node's files.
drop_sealed() {
  local ext
  for ext in "${SEALED_EXTS[@]}"; do
    rm -f "${1:?}/$2.$ext"
  done
}

# remove_sealed <dir> [<node address>]: revoked tokens must leave the repository, or nodes keep
# applying them (and keep keyring-init on the private image) instead of taking the public path.
remove_sealed() {
  local dir=$1 address=${2-} ext removed=()
  if [[ -z $address ]]; then
    [[ -d $dir ]] || return 0
    rm -rf "${dir:?}"
    say "removed $dir: commit that"
    return
  fi
  for ext in "${SEALED_EXTS[@]}"; do
    [[ -e $dir/$address.$ext || -L $dir/$address.$ext ]] && removed+=("$dir/$address.$ext")
  done
  [[ ${#removed[@]} -gt 0 ]] || return 0
  drop_sealed "$dir" "$address"
  say "removed ${removed[*]}: commit that"
}

# sealed_for <dir> <node address> <live token ids>: the node's sealed file holds its one live
# token. A checkout that missed another one's revoke and re-issue still holds the old file, whose
# .id names the revoked token. Regular files only, as node-launcher reads them.
sealed_for() {
  local enc=$1/$2.enc idf=$1/$2.id
  [[ -f $enc && ! -L $enc && -s $enc && -f $idf && ! -L $idf && $3 =~ ^[0-9]+$ ]] || return 1
  [[ $(<"$idf") =~ ^[[:space:]]*$3[[:space:]]*$ ]]
}

# Registry bearer tokens live 15 minutes on GitLab.com, and its registry takes them for 60 seconds
# past their expiry: one minted just before a token was revoked or expired reads for
# BEARER_LIFE_MIN minutes more. mirror waits BEARER_MIN minutes after one, which leaves the
# clocks of GitLab and of the registry the difference.
BEARER_LIFE_MIN=16
BEARER_MIN=20
BEARER_WAIT=$((BEARER_MIN * 60))

# past_credentials: the project's access tokens and its groups' deploy and access tokens that
# read registries, once no longer active, one JSON object per line: key (for the state file),
# name, revoked, expires_at.
past_credentials() {
  local group groups id
  api --paginate "projects/$(project_id)/access_tokens?state=inactive&per_page=100" |
    jq -c --arg p "$PULL_PROJECT" '.[] | select(.active | not) | {key: "\($p) access \(.id)", name, revoked, expires_at}' ||
    return 1
  groups=$(pull_groups) || return 1
  local list
  for group in $groups; do
    id=$(jq -rn --arg g "$group" '$g|@uri')
    if list=$(api --paginate "groups/$id/deploy_tokens?per_page=100" 2>/dev/null); then
      jq -c --arg g "$group" '.[] | select(((.scopes // []) | index("read_registry")) and (.revoked or .expired)) |
        {key: "group \($g) deploy \(.id)", name, revoked, expires_at}' <<<"$list" || return 1
    else
      say "WARNING: cannot list the deploy tokens of group $group: check by hand that none was revoked or expired less than $BEARER_MIN minutes ago"
    fi
    if list=$(api --paginate "groups/$id/access_tokens?per_page=100" 2>/dev/null); then
      jq -c --arg g "$group" '.[] | select((.active | not) and any((.scopes // [])[]; . == "api" or . == "read_api" or . == "read_registry")) |
        {key: "group \($g) access \(.id)", name, revoked, expires_at}' <<<"$list" || return 1
    else
      say "WARNING: cannot list the access tokens of group $group: check by hand that none was revoked or expired less than $BEARER_MIN minutes ago"
    fi
  done
}

cmd_mirror() {
  local net=$1 release=$2 thornode=$3 bifrost=${4-} tag old bifrost_ref
  check_net_release "$net" "$release"
  need jq crane "$GLAB"
  digest_of "$thornode" >/dev/null
  [[ -z $bifrost ]] || digest_of "$bifrost" >/dev/null
  check_pull_project
  lock_project mirror "$net"
  tag=$(image_tag "$net" "$release")

  local re
  re=$(token_regex "$net" "$release")
  # A live token of another release must not be able to read this one.
  old=$(active_tokens "^pull-" | jq -r --arg re "$re" 'select(.name | test($re) | not) | .name')
  [[ -z $old ]] || die "revoke the tokens of the other release first ($(wc -l <<<"$old") live, e.g. $(head -n 1 <<<"$old"))"
  # Registry bearer tokens minted before a revocation stay valid (BEARER_LIFE_MIN). GitLab deletes a
  # token revoked through the API, so the ones revoked here are timed from the state file.
  local state own recent
  state=$(state_file)
  own=$(token_name "$net" "$release" "")
  recent=$(OWN=$own HRP="${ADDRESS_RE%%1*}1" awk -v p="$PULL_PROJECT" -v now="$(date -u +%s)" -v wait="$BEARER_WAIT" '
    # A token of this release is <OWN><node address> (ADDRESS_RE). <OWN>rc1-<address> is another
    # release.
    function own(name, a) {
      if (index(name, ENVIRON["OWN"]) != 1) return 0
      a = substr(name, length(ENVIRON["OWN"]) + 1)
      return index(a, ENVIRON["HRP"]) == 1 && length(a) == length(ENVIRON["HRP"]) + 38 &&
        substr(a, length(ENVIRON["HRP"]) + 1) ~ /^[02-9ac-hj-np-z]+$/
    }
    # A token has a record before its DELETE and one after: the latest counts.
    $1 == "deleted" && $2 == p && !own($5) && (!($3 in at) || $4 + 0 > at[$3]) { at[$3] = $4 + 0 }
    END {
      for (id in at) {
        age = now - at[id]
        if (age < 0) age = 0 # a clock ahead: wait the full time, not longer
        if (age < wait) { n++; if (wait - age > w) w = wait - age }
      }
      if (n) print n, int((w + 59) / 60)
    }' "$state" 2>/dev/null) || recent=''
  [[ -z $recent ]] ||
    die "${recent% *} tokens of another release were revoked less than $BEARER_MIN minutes ago, and registry tokens minted before may still be valid: mirror again in ${recent#* } minutes"
  # Every other token that could read the project, with its expiry in seconds (null: none):
  # its deploy tokens but this release's, its access tokens, and its groups' deploy and access
  # tokens that read registries. check_pull_project refused the active ones.
  local tokens others expired now
  tokens=$(api --paginate "projects/$(project_id)/deploy_tokens?per_page=100") ||
    die "cannot list the deploy tokens of $PULL_PROJECT"
  others=$({
    jq -cs --arg re "$re" --arg p "$PULL_PROJECT" 'add // [] | .[] | select(.name | test($re) | not) |
      {key: "\($p) \(.id)", name, revoked, expires_at}' <<<"$tokens" &&
      past_credentials
  } | jq -c '{key, name, revoked: (.revoked == true), exp: (.expires_at | if . == null then null
    else (if test("T") then sub("\\.[0-9]+"; "") else . + "T00:00:00Z" end) | fromdateiso8601 end)}') ||
    die "cannot read the tokens that could read $PULL_PROJECT"
  now=$(date -u +%s)
  # A token that expired leaves no record either, and registry tokens minted just before stay
  # valid as long. GitLab no longer lists it as active (above), whatever this clock says of it:
  # an expiry ahead of this clock counts as now (wait the full time, not longer).
  expired=$(jq -rs --argjson now "$now" --argjson wait "$BEARER_WAIT" '[.[] | select((.revoked | not) and .exp != null and .exp > $now - $wait) |
    ([.exp, $now] | min) + $wait - $now] |
    if length > 0 then "\(length) \((max + 59) / 60 | floor)" else empty end' <<<"$others") ||
    die "cannot read the tokens that could read $PULL_PROJECT"
  [[ -z $expired ]] ||
    die "${expired% *} tokens that could read $PULL_PROJECT expired less than $BEARER_MIN minutes ago, and registry tokens minted before may still be valid: mirror again in ${expired#* } minutes"
  # A token revoked elsewhere (the GitLab UI) stays listed as revoked, without a time, and one
  # check_pull_project refused may be gone without a trace: ask once per revocation that may be
  # recent (no expiry, or less than BEARER_MIN minutes past it), and keep the answered ones in the state
  # file.
  local key name revoked fresh=() names=() refused='' id
  revoked=$(jq -r --argjson now "$now" --argjson wait "$BEARER_WAIT" 'select(.revoked and (.exp == null or .exp > $now - $wait)) | [.key, .name] | @tsv' <<<"$others") ||
    die "cannot read the tokens that could read $PULL_PROJECT"
  while IFS=$'\t' read -r key name; do
    [[ -n $key ]] || continue
    grep -qxF "$key" "$state" 2>/dev/null && continue
    fresh+=("$key")
    names+=("$name")
  done <<<"$revoked"
  # The refusals of this project that no answer follows.
  [[ ! -e $state ]] ||
    refused=$(awk -v p="$PULL_PROJECT" '{ id = $3 == "" ? "-" : $3 }
      $2 == p && $1 == "refused" { r[id] = 1 } $2 == p && $1 == "answered" { delete r[id] }
      END { for (id in r) print id }' "$state") || die "cannot read $state"
  if [[ ${#fresh[@]} -gt 0 || -n $refused ]]; then
    [[ ${#names[@]} -eq 0 ]] || say "revoked in GitLab, at a time it does not say: ${names[*]}"
    [[ -z $refused ]] || say "an earlier run refused other tokens that could read $PULL_PROJECT, and this run found none of them active"
    confirm_always "Registry tokens minted before a revocation stay valid up to $BEARER_LIFE_MIN minutes: were these revoked more than $BEARER_MIN minutes ago?"
    mkdir -p "$(dirname "$state")"
    if [[ ${#fresh[@]} -gt 0 ]]; then
      printf '%s\n' "${fresh[@]}" >>"$state"
    fi
    if [[ -n $refused ]]; then
      while read -r id; do
        echo "answered $PULL_PROJECT $id"
      done <<<"$refused" >>"$state"
    fi
  fi
  # Only this release's tags stay: the bifrost tag only while bifrost has its own image.
  local keep_bifrost=''
  [[ -n $bifrost && $(digest_of "$bifrost") != "$(digest_of "$thornode")" ]] && keep_bifrost="$tag-bifrost"
  # Nodes with a token of this release may already run what its tags hold. Once no tag holds an
  # image, GitLab may delete it, and such a node can no longer pull it.
  local t live held wanted thornode_digest rc replaced=''
  live=$(active_tokens "$re")
  if [[ -n $live ]]; then
    thornode_digest=$(digest_of "$thornode")
    for t in "$tag" "$tag-bifrost"; do
      rc=0
      held=$(tag_digest "$PULL_REGISTRY/$PULL_PROJECT:$t") || rc=$?
      [[ $rc -ne 2 ]] || die "cannot read $PULL_PROJECT:$t"
      [[ $rc -eq 0 ]] || continue
      wanted=$thornode_digest
      [[ $t == "$tag" || -z $keep_bifrost ]] || wanted=$(digest_of "$bifrost")
      [[ $held == "$wanted" || $held == "$thornode_digest" ]] || replaced="$replaced $t"
    done
  fi
  if [[ -n $replaced ]]; then
    say "nodes hold live $release tokens, and may already run what$replaced holds now: once it is replaced, they must make update to the new entry before they restart"
    say "publish counts nodes by the version they report, not by build: replace it only with a rebuild of the same code"
    confirm_always "Replace it?"
  fi
  delete_tags keep "$tag" ${keep_bifrost:+"$keep_bifrost"}
  # An issue run of another release that found its tags before they went may have created its
  # tokens after the token check above (its own check after creating them then passed). Revoke
  # them before this release's images land, and stop: registry tokens minted with them stay
  # valid (BEARER_LIFE_MIN).
  local late
  late=$(active_tokens "^pull-" | jq -r --arg re "$re" 'select(.name | test($re) | not) | "\(.id) \(.name)"') ||
    die "cannot list the deploy tokens of $PULL_PROJECT"
  if [[ -n $late ]]; then
    say "tokens of another release were created while this mirror ran (an issue run?): revoking them"
    rc=0
    while read -r id name; do
      # shellcheck disable=SC2310 # its failure is reported
      delete_token "$id" "$name" || rc=1
    done <<<"$late"
    [[ $rc -eq 0 ]] || die "revoke the tokens of the other release that list still shows, then mirror again in $BEARER_MIN minutes"
    die "registry tokens minted before a revocation stay valid up to $BEARER_LIFE_MIN minutes: mirror again in $BEARER_MIN minutes"
  fi

  say "Copying $thornode to $PULL_REGISTRY/$PULL_PROJECT:$tag"
  copy_image "$thornode" "$PULL_REGISTRY/$PULL_PROJECT:$tag"
  bifrost_ref="$PULL_REGISTRY/$PULL_PROJECT:$tag@$(digest_of "$thornode")"
  if [[ -n $bifrost && $(digest_of "$bifrost") != "$(digest_of "$thornode")" ]]; then
    say "Copying $bifrost to $PULL_REGISTRY/$PULL_PROJECT:$tag-bifrost"
    copy_image "$bifrost" "$PULL_REGISTRY/$PULL_PROJECT:$tag-bifrost"
    bifrost_ref="$PULL_REGISTRY/$PULL_PROJECT:$tag-bifrost@$(digest_of "$bifrost")"
  fi
  cat <<EOF
Version map entry for thornode-stack/$net.yaml (until the public flip):
      image: $PULL_REGISTRY/$PULL_PROJECT:$tag@$(digest_of "$thornode")
      containers:
        bifrost: $bifrost_ref
EOF
}

build_pullkey() {
  if [[ -n ${PULLKEY-} ]]; then
    [[ -x $PULLKEY ]] || die "PULLKEY=$PULLKEY is not executable"
    return
  fi
  need go
  PULLKEY="$WORKDIR/pullkey"
  ci/images/pullkey/make-binary.sh --native "$PULLKEY" || die "cannot build pullkey"
}

default_api() {
  case $1 in
    mainnet) echo "https://gateway.liquify.com/chain/thorchain_api" ;;
    *) die "set THORNODE_API for $1" ;;
  esac
}

# url_host <url>: the host alone, lower case, without user, port or trailing dot.
url_host() {
  local host=${1#*://}
  host=${host%%[/?#]*}
  host=${host##*@}
  if [[ $host == \[* ]]; then
    host=${host%%]*}]
  else
    host=${host%%:*}
  fi
  host=${host%.}
  printf '%s\n' "$host" | tr '[:upper:]' '[:lower:]'
}

# The APIs to read nodes from: both must serve this net's chain.
# node_apis <net> [strict]: strict (a mainnet publish) always needs the second API.
node_apis() {
  # Apart from local, so that a die in default_api stops the run.
  local api_url url network
  api_url=${THORNODE_API:-$(default_api "$1")}
  NODE_APIS=("$api_url")
  if [[ -n ${THORNODE_API_CHECK-} ]]; then
    [[ $(url_host "$THORNODE_API_CHECK") != "$(url_host "$api_url")" ]] ||
      die "THORNODE_API and THORNODE_API_CHECK are the same host: the second API must be independent"
    NODE_APIS+=("$THORNODE_API_CHECK")
  elif [[ ${PULL_TOKENS_SINGLE_SOURCE-} == 1 && ${2-} != strict ]]; then
    say "WARNING: node data comes from $api_url only"
  elif [[ ${2-} == strict ]]; then
    die "a mainnet publish needs THORNODE_API_CHECK: set it to a second, independent THORNode API"
  else
    die "set THORNODE_API_CHECK to a second, independent THORNode API (or PULL_TOKENS_SINGLE_SOURCE=1)"
  fi
  for url in "${NODE_APIS[@]}"; do
    network=$(curl -sSf --retry 3 "$url/cosmos/base/tendermint/v1beta1/node_info" | jq -r .default_node_info.network) ||
      die "cannot read the chain id from $url"
    [[ $network == "$CHAIN_ID" ]] || die "$url serves $network, not $1 ($CHAIN_ID)"
  done
}

# "<address> <pubkey>" for the Active nodes, sorted.
list_nodes() {
  curl -sSf --retry 3 "$1/thorchain/nodes" |
    jq -r '.[] | select(.status == "Active")
      | select(.pub_key_set.secp256k1 != null and .pub_key_set.secp256k1 != "")
      | "\(.node_address) \(.pub_key_set.secp256k1)"' | sort
}

cmd_issue() {
  local net=$1 release=$2 expires=$3 replace=${4-} today low high real
  check_net_release "$net" "$release"
  [[ -z $replace || $replace == --replace ]] || die "unknown option $replace"
  need jq curl "$GLAB"
  [[ $expires =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || die "expires must be YYYY-MM-DD"
  # A day that exists: the range check below compares strings, and GitLab would refuse it only
  # once the first token is being created.
  real=$(date -u -d "$expires" +%F 2>/dev/null || date -u -j -f %F "$expires" +%F 2>/dev/null || true)
  [[ $real == "$expires" ]] || die "expires is not a date: $expires"
  today=$(date -u +%F)
  low=$(date -u -d "+$MIN_DAYS days" +%F 2>/dev/null || date -u -v+"${MIN_DAYS}"d +%F)
  high=$(date -u -d "+$MAX_DAYS days" +%F 2>/dev/null || date -u -v+"${MAX_DAYS}"d +%F)
  [[ ! $expires < $low && ! $expires > $high ]] ||
    die "expires must be $MIN_DAYS to $MAX_DAYS days out ($low to $high, today is $today)"
  check_pull_project
  local tag tags
  tag=$(image_tag "$net" "$release")
  tags=$(list_tags)
  release_only "$tag" "$tags" ||
    die "$PULL_PROJECT must hold $tag (and $tag-bifrost, if any) and no other tag: run mirror first"

  WORKDIR=$(mktemp -d)
  build_pullkey

  # Tokens go to whichever keys the API returns: check them against a second source.
  local nodes check dir url
  node_apis "$net"
  nodes=$(list_nodes "${NODE_APIS[0]}") || die "cannot list nodes from ${NODE_APIS[0]}"
  [[ -n $nodes ]] || die "no Active nodes at ${NODE_APIS[0]}"
  for url in "${NODE_APIS[@]:1}"; do
    check=$(list_nodes "$url") || die "cannot list nodes from $url"
    [[ $check == "$nodes" ]] || die "${NODE_APIS[0]} and $url disagree on the Active nodes or their keys"
  done
  # Every node, before anything is written, asked or locked.
  local address pubkey
  while read -r address pubkey; do
    [[ $address =~ ^$ADDRESS_RE$ ]] || die "$address is not a $net node address"
    [[ $pubkey == "${PUB_HRP}1"* ]] || die "$pubkey is not a $net node key"
  done <<<"$nodes"

  dir="pull-tokens/$net/$release"
  mkdir -p "$dir"
  say "$(wc -l <<<"$nodes") Active nodes on $net; tokens expire $expires; writing $dir"
  confirm "Create and seal one deploy token per Active node on $PULL_PROJECT?"
  # The tokens go out under the lock: check the tags again, now that no mirror can run.
  lock_project issue "$net"
  tags=$(list_tags)
  release_only "$tag" "$tags" ||
    die "$PULL_PROJECT must hold $tag (and $tag-bifrost, if any) and no other tag: run mirror first"

  local live out name response id stale failure created=0 skipped=0 made=()
  live=$(active_tokens "$(token_regex "$net" "$release")")
  # A live token without its file here is replaced (revoked) below. Many of them mean the wrong
  # checkout (one without pull-tokens/<net>/<release>/, or one that missed a re-issue), and nodes
  # may already use them.
  # Per node, in the order of $nodes: its live token ids, and whether its files hold that token.
  local orphans=0 stales=() sealed=() i=0
  while read -r address pubkey; do
    name=$(token_name "$net" "$release" "$address")
    stale=$(jq -r --arg name "$name" 'select(.name == $name) | .id' <<<"$live")
    stales+=("$stale")
    if [[ -n $stale ]] && sealed_for "$dir" "$address" "$stale"; then
      sealed+=(1)
    else
      sealed+=('')
      [[ -z $stale ]] || orphans=$((orphans + 1))
    fi
  done <<<"$nodes"
  if [[ $orphans -gt 0 && -z $replace ]]; then
    confirm_always "$orphans nodes have a live token but no sealed file for it in $dir: is this the right, up-to-date checkout? Replacing revokes tokens nodes may already use (--replace skips this question)"
  fi
  while read -r address pubkey; do
    out="$dir/$address.enc"
    name=$(token_name "$net" "$release" "$address")
    stale=${stales[i]}
    if [[ -n ${sealed[i]} ]]; then
      i=$((i + 1))
      skipped=$((skipped + 1))
      continue
    fi
    i=$((i + 1))
    # Replacing a node's token: its old files go first, so an interrupted run never leaves an
    # old file next to a new live token.
    drop_sealed "$dir" "$address"
    # A live token without a file (an interrupted run) is unusable: revoke it first.
    for id in $stale; do
      delete_token "$id" "$name"
    done
    response=$(jq -n --arg name "$name" --arg expires "$expires" \
      '{name: $name, expires_at: $expires, scopes: ["read_registry"]}' |
      api -X POST "projects/$(project_id)/deploy_tokens" -H "Content-Type: application/json" --input -) ||
      die "cannot create the token for $address"
    # printf and a pipe, never a here-string: bash < 5.1 writes here-strings to a temp file.
    id=$(printf '%s' "$response" | jq -r .id)
    if [[ ! $id =~ ^[0-9]+$ ]]; then
      response=
      die "GitLab returned no token id for $address: revoke its token with ./scripts/pull-tokens.sh revoke $net $release $address"
    fi
    # The token exists from here: any failure to write its files revokes it.
    failure=''
    if ! printf '%s' "$response" |
      jq -c --arg registry "$PULL_REGISTRY/$PULL_PROJECT" --arg node "$address" --arg release "$release" --arg expires "$expires" \
        '{v: 1, registry: $registry, username: .username, token: .token, node: $node, release: $release, expires: $expires}' |
      "$PULLKEY" seal --hrp "$PUB_HRP" --pubkey "$pubkey" >"$out.tmp"; then
      failure="cannot seal the token for $address"
    elif ! printf '%s\n' "$id" >"$dir/$address.id"; then
      failure="cannot write $dir/$address.id"
    elif ! mv "$out.tmp" "$out"; then
      failure="cannot write $out"
    fi
    response=
    if [[ -n $failure ]]; then
      rm -f "$out.tmp"
      drop_sealed "$dir" "$address"
      # shellcheck disable=SC2310 # its failure is reported
      delete_token "$id" "$name" ||
        die "$failure: revoke its token with ./scripts/pull-tokens.sh revoke $net $release $address"
      die "$failure (revoked it)"
    fi
    created=$((created + 1))
    made+=("$id $address")
    sleep 0.2 # stay well below the GitLab.com API rate limits
  done <<<"$nodes"
  # A mirror of another release since the tag check above may have removed this release's tags
  # and copied its own images: these tokens would pull them. A mirror that removes the tags after
  # this check finds these tokens before it copies, and revokes them.
  local held entry why='' failed=()
  if [[ $created -gt 0 ]]; then
    if ! held=$(registry_tags); then
      why="cannot list the tags of $PULL_PROJECT to check that it still holds only $release"
    elif ! release_only "$tag" "$held"; then
      why="$PULL_PROJECT no longer holds only $release (a mirror of another release ran meanwhile?)"
    fi
  fi
  if [[ -n $why ]]; then
    say "$why: revoking the $created tokens this run created"
    # Every one of them, though one fails: that mirror may have revoked some already.
    for entry in "${made[@]}"; do
      read -r id address <<<"$entry"
      drop_sealed "$dir" "$address"
      # shellcheck disable=SC2310 # its failure is reported
      delete_token "$id" "$(token_name "$net" "$release" "$address")" || failed+=("$address")
    done
    [[ ${#failed[@]} -eq 0 ]] ||
      die "if list still shows their tokens, revoke them with ./scripts/pull-tokens.sh revoke $net $release <address>: ${failed[*]}"
    die "issue again once $PULL_PROJECT holds only $release (mirror it first)"
  fi
  say "created $created tokens, $skipped nodes already had a live one; commit $dir in the version-map MR"

  # Nodes that left the Active set since the last issue keep no token.
  local churned token_id
  churned=$(active_tokens "$(token_regex "$net" "$release")" |
    jq -r --arg prefix "pull-$net-$release-" --arg active "$(awk '{print $1}' <<<"$nodes")" \
      '($active | split("\n")) as $a | select((.name | ltrimstr($prefix)) as $n | $a | index($n) | not) | "\(.id) \(.name | ltrimstr($prefix))"')
  if [[ -n $churned ]]; then
    say "these nodes left the Active set and still have a $release token:"
    while read -r token_id address; do
      say "  $address"
    done <<<"$churned"
    say "a node that already runs the private image loses it on its next restart once its token is revoked"
    if ask_always "Revoke their tokens now?"; then
      while read -r token_id address; do
        delete_token "$token_id" "$(token_name "$net" "$release" "$address")"
        remove_sealed "$dir" "$address"
      done <<<"$churned"
    else
      say "kept them: revoke one later with ./scripts/pull-tokens.sh revoke $net $release <node address>"
    fi
  fi
}

cmd_list() {
  need jq "$GLAB"
  check_net "${1-}"
  local re="^pull-$1-"
  if [[ -n ${2-} ]]; then
    check_net_release "$1" "$2"
    re=$(token_regex "$1" "$2")
  fi
  active_tokens "$re" | jq -r '"\(.id) \(.expires_at) \(.name)"'
}

revoke_matching() {
  local re=$1 tokens id name
  tokens=$(active_tokens "$re")
  if [[ -z $tokens ]]; then
    say "no active tokens match $re"
    return
  fi
  confirm "Revoke $(wc -l <<<"$tokens") deploy tokens matching $re on $PULL_PROJECT?"
  while read -r id name; do
    delete_token "$id" "$name"
  done < <(jq -r '"\(.id) \(.name)"' <<<"$tokens")
  say "revoked $(wc -l <<<"$tokens") tokens"
}

cmd_revoke() {
  need jq "$GLAB"
  check_net "${1-}"
  local dir
  if [[ ${2-} == --all ]]; then
    revoke_matching "^pull-$1-"
    for dir in pull-tokens/"$1"/*/; do
      if [[ -d $dir ]]; then
        remove_sealed "${dir%/}"
      fi
    done
    return 0
  fi
  check_net_release "$1" "${2-}"
  if [[ -n ${3-} ]]; then
    [[ $3 =~ ^$ADDRESS_RE$ ]] || die "$3 is not a $1 node address"
    revoke_matching "$(token_regex "$1" "$2" "$3")"
    remove_sealed "pull-tokens/$1/$2" "$3"
    return
  fi
  revoke_matching "$(token_regex "$1" "$2")"
  remove_sealed "pull-tokens/$1/$2"
}

# A coordinated upgrade goes public at H-2h. The time to H is an estimate from the block time,
# measured over the last COORDINATED_BLOCKS blocks on each API (not assumed). That average can
# run slower than the median block time an announced H-2h is worked out with (6.3-6.4 against
# 6.12 s/block on mainnet: 3-4 minutes over 2 hours), so publish --coordinated also takes the
# COORDINATED_SLACK_MIN minutes before H-2h, and refuses anything earlier. It refuses a release
# with no upgrade height too: a patch release waits for the majority instead.
COORDINATED_MIN=120
COORDINATED_SLACK_MIN=5
COORDINATED_MAX_MIN=$((COORDINATED_MIN + COORDINATED_SLACK_MIN))
COORDINATED_BLOCKS=1000
coordinated_check() {
  local net=$1 release=$2 height url latest now old rate eta min
  height=$(awk -v tag=":$net-$release@" '/^ *- height: / { h = $3 } /^ *image: / && index($0, tag) { print h; exit }' "thornode-stack/$net.yaml")
  [[ $height =~ ^[0-9]+$ ]] ||
    die "thornode-stack/$net.yaml has no upgrade height for $release: --coordinated is for an upgrade at a height ahead"
  for url in "${NODE_APIS[@]}"; do
    read -r latest now < <(curl -sSf --retry 3 "$url/cosmos/base/tendermint/v1beta1/blocks/latest" |
      jq -r '"\(.block.header.height) \(.block.header.time | sub("\\.[0-9]+"; "") | fromdateiso8601)"') ||
      die "cannot read the latest block from $url"
    [[ $latest =~ ^[0-9]{1,12}$ && $now =~ ^[0-9]{1,12}$ ]] || die "$url returned a malformed latest block"
    old=$(curl -sSf --retry 3 "$url/cosmos/base/tendermint/v1beta1/blocks/$((latest - COORDINATED_BLOCKS))" |
      jq -r '.block.header.time | sub("\\.[0-9]+"; "") | fromdateiso8601') ||
      die "cannot read block $((latest - COORDINATED_BLOCKS)) from $url"
    [[ $old =~ ^[0-9]{1,12}$ ]] || die "$url returned a malformed block time"
    # The rate is rounded for the message only: the estimate uses the measured time.
    rate=$(awk -v a="$now" -v b="$old" -v n="$COORDINATED_BLOCKS" 'BEGIN { printf "%.2f", (a - b) / n }')
    eta=$(awk -v h="$height" -v l="$latest" -v a="$now" -v b="$old" -v n="$COORDINATED_BLOCKS" 'BEGIN { printf "%d", (h - l) * (a - b) / n }')
    min=$(((eta + 59) / 60))
    # A height the chain already passed is a patch release: it waits for the majority.
    [[ $height -gt $latest ]] ||
      die "$height is already passed (latest $latest at $url): $release is a patch release, publish it without --coordinated once most Active nodes run it"
    say "upgrade height $height, latest $latest at $url: about $min min to go at ${rate}s/block"
    [[ $eta -le $((COORDINATED_MAX_MIN * 60)) ]] ||
      die "publish --coordinated runs from $COORDINATED_MAX_MIN min before the height (H-2h, and $COORDINATED_SLACK_MIN min for the estimate): $height is still about $min min away at $url"
  done
}

# How many Active nodes run at least the release, per source: "<on release> <active>". Versions
# compare by semver precedence: 3.22.0-rc1 < 3.22.0-rc2 < 3.22.0 < 3.22.1.
release_adoption() {
  curl -sSf --retry 3 "$1/thorchain/nodes" | jq -r '.[] | select(.status == "Active") | .version' |
    awk -v release="$2" '
      function cmp_ident(x, y) {
        if (x ~ /^[0-9]+$/ && y ~ /^[0-9]+$/) return (x + 0 > y + 0) - (x + 0 < y + 0)
        if (x ~ /^[0-9]+$/) return -1
        if (y ~ /^[0-9]+$/) return 1
        return (x > y) - (x < y)
      }
      function semver_cmp(v, r,  vc, rc, vp, rp, va, ra, i, n, c, vn, rn) {
        vp = ""; rp = ""
        if (index(v, "-")) { vp = substr(v, index(v, "-") + 1); v = substr(v, 1, index(v, "-") - 1) }
        if (index(r, "-")) { rp = substr(r, index(r, "-") + 1); r = substr(r, 1, index(r, "-") - 1) }
        split(v, vc, "."); split(r, rc, ".")
        for (i = 1; i <= 3; i++) { c = (vc[i] + 0 > rc[i] + 0) - (vc[i] + 0 < rc[i] + 0); if (c) return c }
        if (vp == "" && rp == "") return 0
        if (vp == "") return 1
        if (rp == "") return -1
        vn = split(vp, va, "."); rn = split(rp, ra, ".")
        n = vn < rn ? vn : rn
        for (i = 1; i <= n; i++) { c = cmp_ident(va[i], ra[i]); if (c) return c }
        return (vn > rn) - (vn < rn)
      }
      { n++; if (semver_cmp($1, release) >= 0) on++ }
      END { print on + 0, n + 0 }'
}

cmd_publish() {
  local coordinated='' args=() arg
  for arg in "$@"; do
    if [[ $arg == --coordinated ]]; then coordinated=1; else args+=("$arg"); fi
  done
  [[ ${#args[@]} -eq 3 || ${#args[@]} -eq 4 ]] || usage
  local net=${args[0]} release=${args[1]} want=${args[2]} want_bifrost=${args[3]-}
  local tag digest bifrost_digest public public_bifrost published published_bifrost existing src dst url on active adoption rc
  check_net_release "$net" "$release"
  need crane jq curl
  [[ $want =~ ^sha256:[0-9a-f]{64}$ && (-z $want_bifrost || $want_bifrost =~ ^sha256:[0-9a-f]{64}$) ]] ||
    die "the digests must look like sha256:<64 hex>"

  tag=$(image_tag "$net" "$release")
  # The digests in the version map, not whatever the private tags point at now.
  rc=0
  digest=$(tag_digest "$PULL_REGISTRY/$PULL_PROJECT:$tag") || rc=$?
  [[ $rc -ne 2 ]] || die "cannot read $PULL_PROJECT:$tag"
  [[ $rc -eq 0 ]] || die "no $tag in $PULL_PROJECT"
  [[ $digest == "$want" ]] || die "$PULL_PROJECT:$tag is $digest, not $want"
  rc=0
  bifrost_digest=$(tag_digest "$PULL_REGISTRY/$PULL_PROJECT:$tag-bifrost") || rc=$?
  [[ $rc -ne 2 ]] || die "cannot read $PULL_PROJECT:$tag-bifrost"
  [[ $bifrost_digest == "$want_bifrost" ]] ||
    die "$PULL_PROJECT:$tag-bifrost is ${bifrost_digest:-missing}, not ${want_bifrost:-missing}"
  # A Bifrost-only patch (this release's public THORNode image with a new bifrost one) has no
  # adoption signal: nodes report only their THORNode version, so the node checks below say
  # nothing about it. The copies further down go bifrost first, so a run cut short is not taken
  # for one.
  if [[ -n $bifrost_digest ]]; then
    rc=0
    published=$(tag_digest "$PUBLIC_REPO:$tag") || rc=$?
    [[ $rc -ne 2 ]] || die "cannot read $PUBLIC_REPO:$tag"
    rc=0
    published_bifrost=$(tag_digest "$PUBLIC_REPO:$tag-bifrost") || rc=$?
    [[ $rc -ne 2 ]] || die "cannot read $PUBLIC_REPO:$tag-bifrost"
    [[ $published != "$digest" || $published_bifrost == "$bifrost_digest" ]] ||
      die "$PUBLIC_REPO:$tag is already public with $digest and only bifrost changed: a Bifrost-only patch has no adoption signal, so publish refuses it. It goes public by the manual copy in docs/Private-Image-Pull.md (a publish --bifrost-only mode is future work)"
  fi

  # A patch release (it replaces the image of a height the chain already passed) opens to
  # Standby nodes and fullnodes only once more than half of the Active nodes run it. A
  # coordinated upgrade flips at H-2h instead.
  if [[ $net == mainnet ]]; then node_apis "$net" strict; else node_apis "$net"; fi
  if [[ -n $coordinated ]]; then
    coordinated_check "$net" "$release"
  else
    for url in "${NODE_APIS[@]}"; do
      # Not a process substitution, whose failure nothing sees: awk alone would read as 0 of 0.
      adoption=$(release_adoption "$url" "$release") || die "cannot read node versions from $url"
      read -r on active <<<"$adoption"
      [[ $on =~ ^[0-9]+$ && $active =~ ^[0-9]+$ ]] || die "cannot read node versions from $url"
      [[ $active -gt 0 && $((on * 2)) -gt $active ]] ||
        die "$on of $active Active nodes run $release at $url: publish a patch release once more than half do (--coordinated is only for an upgrade height still ahead)"
      say "$on of $active Active nodes run $release at $url"
    done
  fi

  # Each digest also gets a tag no other build writes, so the pinned digest stays referenced
  # (and out of garbage collection) if a later build reuses <net>-<release>.
  for src in ${bifrost_digest:+"$tag-bifrost@$bifrost_digest"} "$tag@$digest"; do
    for dst in "$PUBLIC_REPO:${src%@*}" "$PUBLIC_REPO:${src%@*}-${src: -64:12}"; do
      rc=0
      existing=$(tag_digest "$dst") || rc=$?
      [[ $rc -ne 2 ]] || die "cannot read $dst"
      if [[ $rc -eq 0 ]]; then
        [[ $existing == "${src#*@}" ]] || die "$dst already exists with $existing, not ${src#*@}"
        say "$dst already has ${src#*@}"
      else
        confirm "Publish ${src#*@} as $dst?"
        copy_image "$PULL_REGISTRY/$PULL_PROJECT:$src" "$dst"
      fi
    done
  done
  public="$PUBLIC_REPO:$tag@$digest"
  public_bifrost=$public
  [[ -z $bifrost_digest ]] || public_bifrost="$PUBLIC_REPO:$tag-bifrost@$bifrost_digest"
  cat <<EOF
Version map entry for thornode-stack/$net.yaml (operators without a token pull this):
      image: $public
      containers:
        bifrost: $public_bifrost
Every node, token holders included, must run make update after this flip.
After that: pull-tokens.sh cleanup $net $release.
EOF
}

cmd_cleanup() {
  local net=$1 release=$2
  check_net_release "$net" "$release"
  need jq "$GLAB"
  # Nodes keep pulling the private image until they update to the flipped version map.
  if grep -qF -e "$PULL_REGISTRY/$PULL_PROJECT:" -e "$PULL_REGISTRY/$PULL_PROJECT@" "thornode-stack/$net.yaml"; then
    die "thornode-stack/$net.yaml still references $PULL_PROJECT: merge the public flip first"
  fi
  confirm "Every $net node must have run make update since the public flip, or it can no longer pull its image. Clean up $release?"
  revoke_matching "$(token_regex "$net" "$release")"
  delete_tags only "$(image_tag "$net" "$release")" "$(image_tag "$net" "$release")-bifrost"
  remove_sealed "pull-tokens/$net/$release"
}

cmd_unlock() {
  need jq "$GLAB"
  check_net "${1-}"
  local held
  held=$(lock_value) || die "cannot read the CI/CD variables of $PULL_PROJECT"
  if [[ -z $held ]]; then
    say "$PULL_PROJECT is not locked"
    return 0
  fi
  say "$PULL_PROJECT is locked: $held"
  confirm_always "Remove the lock? Only once that run is gone: a mirror and an issue run of two releases at once can give one release's tokens the other"
  # Another run may have taken it meanwhile: remove only the lock shown.
  [[ $(lock_value) == "$held" ]] || die "the lock of $PULL_PROJECT changed meanwhile: left it"
  api -X DELETE "projects/$(project_id)/$LOCK_PATH" --silent || die "cannot remove $LOCK_KEY from $PULL_PROJECT"
  say "unlocked $PULL_PROJECT"
}

usage() {
  sed -n '2,12p' "$SELF" | sed 's/^# \{0,1\}//' >&2
  exit 2
}

trap on_exit EXIT
signals_exit
[[ $# -gt 0 ]] || usage
command=$1
shift
case "$command:$#" in
  mirror:3 | mirror:4) cmd_mirror "$@" ;;
  issue:3 | issue:4) cmd_issue "$@" ;;
  list:1 | list:2) cmd_list "$@" ;;
  revoke:2 | revoke:3) cmd_revoke "$@" ;;
  publish:3 | publish:4 | publish:5) cmd_publish "$@" ;;
  cleanup:2) cmd_cleanup "$@" ;;
  unlock:1) cmd_unlock "$@" ;;
  *) usage ;;
esac
