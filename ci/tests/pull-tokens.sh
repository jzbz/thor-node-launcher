#!/usr/bin/env bash
# Tests for scripts/pull-tokens.sh, scripts/check-pullkey-image.sh and setup_pull_secret in
# scripts/core.sh, against mock glab, curl, crane and kubectl, with the real pullkey built from
# ci/images/pullkey. Needs go, jq, helm (with thornode-stack dependencies buildable), python3 with
# PyYAML (the yq stand-in), util-linux script and setsid, and GNU date.
# shellcheck disable=SC2310,SC2312,SC2030,SC2031 # assertions check their substitutions; subshells scope env
set -euo pipefail
# A step outside the checks that fails stops the run: say where, not only that it stopped.
trap 'echo "STOPPED at ci/tests/pull-tokens.sh:$LINENO: $BASH_COMMAND" >&2' ERR

REPO=$(cd "$(dirname "$0")/../.." && pwd)
ROOT=$(mktemp -d)
trap 'chmod -R u+w "$ROOT"; rm -rf "$ROOT"' EXIT
export ROOT
# The values files the hook writes stay under $ROOT.
mkdir -p "$ROOT/tmp"
export TMPDIR="$ROOT/tmp"
PASS=0
FAIL=0

check() {
  local name=$1
  shift
  if "$@"; then
    PASS=$((PASS + 1))
    echo "ok   $name"
  else
    FAIL=$((FAIL + 1))
    echo "FAIL $name"
  fi
}
fails() {
  ! "$@" >/dev/null 2>&1
}
# jq_true <jq args>: jq prints exactly true. jq 1.6 -e (Debian bookworm, CI) succeeds on empty
# input, so a check of a file nothing wrote would pass.
jq_true() {
  [[ $(jq "$@") == true ]]
}
export -f jq_true
fails_with() { # fails_with <text> <command>...: the command fails, and says <text>
  local text=$1 out
  shift
  if out=$("$@" 2>&1); then
    return 1
  fi
  [[ $out == *"$text"* ]]
}
stopped_saying() { # stopped_saying <text> <output>: the run stopped ($stopped), saying <text>
  [[ $stopped == yes && $2 == *"$1"* ]]
}
wait_for() { # wait_for <text> <file>: until <file> holds <text>, 60 seconds at most
  local i
  for ((i = 0; i < 600; i++)); do
    grep -qF -- "$1" "$2" 2>/dev/null && return 0
    sleep 0.1
  done
  return 1
}
no_tty() { # run without a controlling terminal, so questions from /dev/tty fail
  if command -v setsid >/dev/null 2>&1; then
    setsid -w "$@"
  else
    python3 -c 'import os, sys; os.setsid(); os.execvp(sys.argv[1], sys.argv[1:])' "$@"
  fi
}
has() { # has <file> <fixed string>
  grep -qF -- "$2" "$1"
}

# Known keys (see ci/images/pullkey/pullkey_test.go: cosmos-sdk derivations).
DOG_MNEMONIC="dog dog dog dog dog dog dog dog dog dog dog dog dog dog dog dog dog dog dog dog dog dog dog fossil"
DOG_ADDR=thor1zf3gsk7edzwl9syyefvfhle37cjtql35nd8hd7
DOG_PUB=thorpub1addwnpepqfshsq2y6ejy2ysxmq4gj8n8mzuzyulk9wh4n946jv5w2vpwdn2yuk3j50n
TORNADO_ADDR=thor1eps7m2dn2nupwur902l36yg5c64h8swxxkkpp7
TORNADO_PUB=thorpub1addwnpepqdrm36anaha4n2jpcvx6zpt8aw70srh70zx34qqhrv3cmlucfydty5vmthn
BANANA_ADDR=thor14sqlvu3dtgmtuhqzj7nz4z3ydrp3062nudgz7y
BANANA_PUB=thorpub1addwnpepqf4vu5lnxe3lapae703mnlq3g563rlr36tfzg9gquvfeh8kuprvpqkuusxn
BADGE_MNEMONIC="badge return cute fever special local auction slam modify shock finger spell estate version relief"
BADGE_PUB=thorpub1addwnpepq0gd6xfvxxc64p7me4f9v0dlxmpxeju9j2lr88z7zejaeepgsrg468rtpvn
PULL_REPO=registry.gitlab.com/thorchain/thornode-release-pull

mkdir -p "$ROOT/bin" "$ROOT/state"
"$REPO/ci/images/pullkey/make-binary.sh" --native "$ROOT/bin/pullkey"
(cd "$ROOT" && "$REPO/ci/images/pullkey/make-binary.sh" pullkey-linux-amd64)
check "make-binary.sh writes a relative output path in the caller's directory" test -s "$ROOT/pullkey-linux-amd64"

# --- mocks -----------------------------------------------------------------------------

cat >"$ROOT/bin/glab" <<'EOF'
#!/usr/bin/env bash
# Mock glab api: deploy tokens, registry tags and access of one project, kept in $ROOT/state.
set -euo pipefail
S=$ROOT/state
printf '%s\n' "$*" >>"$S/glab.log"
[[ $1 == api ]] || exit 2
shift
method=GET input=
args=() fields=()
while [[ $# -gt 0 ]]; do
  case $1 in
    -X) method=$2; shift 2 ;;
    -f) fields+=("$2"); shift 2 ;;
    --input) input=$(cat); shift 2 ;;
    -H) shift 2 ;;
    --paginate | --silent) shift ;;
    *) args+=("$1"); shift ;;
  esac
done
path=${args[0]}
touch "$S/tokens.jsonl"
# As GitLab lists them: the expiry is a time, and an expired token is not active.
listed='map(.expires_at |= if . == null or test("T") then . else . + "T00:00:00.000Z" end)'
case "$method $path" in
  "GET projects/"*"/deploy_tokens?active=true"*)
    # MOCK_GITLAB_AHEAD: GitLab's clock is ahead of this one by that many seconds.
    jq -s "$listed"' | [.[] | select((.revoked | not) and (.expires_at == null or
      (.expires_at | sub("\\.[0-9]+"; "") | fromdateiso8601) > now + ($ENV.MOCK_GITLAB_AHEAD // "0" | tonumber)))]' "$S/tokens.jsonl" ;;
  "GET projects/"*"/deploy_tokens"*)
    jq -s "$listed" "$S/tokens.jsonl" ;;
  "POST projects/"*"/deploy_tokens")
    id=$(jq -s --argjson c "$(cat "$S/next-id" 2>/dev/null || echo 0)" '[(map(.id) | max // 0), $c] | max + 1' "$S/tokens.jsonl")
    echo "$id" >"$S/next-id"
    name=$(jq -r .name <<<"$input")
    jq -c --argjson id "$id" '{id: $id, name, expires_at, revoked: false}' <<<"$input" >>"$S/tokens.jsonl"
    # MOCK_MIRROR_DURING_ISSUE: a mirror replaces the project's tags with this one meanwhile, and
    # with MOCK_MIRROR_REVOKES revokes the token just created (its check after removing the tags).
    if [[ -n ${MOCK_MIRROR_DURING_ISSUE-} && $(cat "$S/tags") != "$MOCK_MIRROR_DURING_ISSUE" ]]; then
      echo "$MOCK_MIRROR_DURING_ISSUE" >"$S/tags"
      if [[ -n ${MOCK_MIRROR_REVOKES-} ]]; then
        jq -c --argjson id "$id" 'select(.id != $id)' "$S/tokens.jsonl" >"$S/t" && mv "$S/t" "$S/tokens.jsonl"
        echo "mirror revoked $id" >>"$S/events"
      fi
    fi
    # MOCK_POST_SEES <file>: record whether that file is there when a token is created.
    if [[ -n ${MOCK_POST_SEES-} ]]; then
      if [[ -e $MOCK_POST_SEES ]]; then echo "post: file there" >>"$S/events"; else echo "post: no file" >>"$S/events"; fi
    fi
    # MOCK_TAGS_FAIL_AFTER_POST: listing the tags fails once a token was created.
    [[ -z ${MOCK_TAGS_FAIL_AFTER_POST-} ]] || touch "$S/tags-fail"
    jq -n --argjson id "$id" --arg name "$name" \
      '{id: $id, name: $name, username: "gitlab+deploy-token-\($id)", token: "SECRETMARK-\($id)-token", revoked: false}' ;;
  "DELETE projects/"*"/deploy_tokens/"*)
    id=${path##*/}
    # MOCK_DELETE_SLOW: GitLab answers 30 minutes after the request (its record is moved back).
    # MOCK_DELETE_STOP: as slow, and the run is stopped during the request, which GitLab carries
    # out. MOCK_DELETE_FAIL: the request fails and deletes nothing. MOCK_DELETE_FAIL_NEW: as
    # MOCK_DELETE_FAIL, for the newest token only.
    if [[ -n ${MOCK_DELETE_SLOW-}${MOCK_DELETE_STOP-} ]]; then
      awk -v id="$id" -v t="$(($(date -u +%s) - 1800))" '$1 == "deleted" && $3 == id { $4 = t } 1' \
        "$PULL_TOKENS_STATE" >"$S/r" && mv "$S/r" "$PULL_TOKENS_STATE"
    fi
    [[ -z ${MOCK_DELETE_STOP-} ]] || kill -TERM "$PPID"
    if [[ -n ${MOCK_DELETE_FAIL-} || (-n ${MOCK_DELETE_FAIL_NEW-} && $id == "$(cat "$S/next-id" 2>/dev/null)") ]]; then
      echo "500 Internal Server Error" >&2
      exit 1
    fi
    if ! grep -q "\"id\":$id," "$S/tokens.jsonl"; then
      echo "404 Not Found" >&2
      exit 1
    fi
    jq -c --argjson id "$id" 'select(.id != $id)' "$S/tokens.jsonl" >"$S/t" && mv "$S/t" "$S/tokens.jsonl"
    echo "revoked $id" >>"$S/events" ;;
  "GET projects/"*"/registry/repositories"*)
    [[ -z ${MOCK_TAGS_FAIL-} && ! -e $S/tags-fail ]] || exit 1
    # MOCK_ISSUE_DURING_MIRROR: an issue run that read the tags creates a token of this name (id 900).
    if [[ -n ${MOCK_ISSUE_DURING_MIRROR-} ]] && ! grep -q '"id":900,' "$S/tokens.jsonl"; then
      echo "{\"id\":900,\"name\":\"$MOCK_ISSUE_DURING_MIRROR\",\"expires_at\":null,\"revoked\":false}" >>"$S/tokens.jsonl"
    fi
    jq -n --rawfile tags "$S/tags" '[{id: 7, path: "thorchain/thornode-release-pull", tags: [$tags | split("\n")[] | select(. != "") | {name: .}]}]' ;;
  "DELETE projects/"*"/registry/repositories/7/tags/"*)
    tag=${path##*/}
    grep -vx "$tag" "$S/tags" >"$S/t" || true
    mv "$S/t" "$S/tags"
    echo "deleted tag $tag" >>"$S/events" ;;
  "GET projects/"*"/access_tokens"*)
    # MOCK_PAST_ACCESS_TOKENS, MOCK_GROUP_DEPLOY_ALL, MOCK_GROUP_ACCESS_ALL: tokens no longer
    # active, as GitLab lists them.
    if [[ -n ${MOCK_ACCESS_TOKEN-} ]]; then echo '[{"name":"ci-bot","active":true}]'
    elif [[ $path == *state=inactive* ]]; then echo "${MOCK_PAST_ACCESS_TOKENS:-[]}"
    else echo '[]'; fi ;;
  "GET groups/"*"/deploy_tokens?active=true"*)
    if [[ -n ${MOCK_GROUP_DEPLOY_TOKEN-} ]]; then echo '[{"name":"group-ci","scopes":["read_registry"]}]'; else echo '[]'; fi ;;
  "GET groups/"*"/deploy_tokens"*)
    echo "${MOCK_GROUP_DEPLOY_ALL:-[]}" ;;
  "GET groups/"*"/access_tokens"*)
    [[ -z ${MOCK_GROUP_ACCESS_UNREADABLE-} ]] || exit 1
    [[ -z ${MOCK_GROUP_ACCESS_ALL-} ]] || { echo "$MOCK_GROUP_ACCESS_ALL"; exit 0; }
    # MOCK_GROUP_ACCESS_TOKEN: the scope of an active group access token (none: no scopes listed).
    if [[ -n ${MOCK_GROUP_ACCESS_TOKEN-} ]]; then
      jq -n --arg s "$MOCK_GROUP_ACCESS_TOKEN" '[{name: "group-bot", active: true, scopes: (if $s == "none" then null else [$s] end)}]'
    else
      echo '[]'
    fi ;;
  "GET projects/"*"/members/all"*)
    echo '[{"username":"itz","access_level":50}]' ;;
  # The lock, a CI/CD variable kept in $S/lock: GitLab creates a key once. MOCK_LOCK_FAIL: GitLab
  # refuses to create it (CI/CD off, or no Maintainer); MOCK_LOCK_LOST: it creates it, and the
  # answer is lost. MOCK_VARIABLES_FAIL: the variables cannot be listed. MOCK_UNLOCK_FAIL: the
  # DELETE fails.
  "POST projects/"*"/variables")
    [[ -z ${MOCK_LOCK_FAIL-} ]] || exit 1
    # MOCK_LOCK_RELEASED: the first request finds the lock, whose run then removes it.
    if [[ -n ${MOCK_LOCK_RELEASED-} && ! -e $S/released ]]; then
      touch "$S/released"
      exit 1
    fi
    [[ ! -e $S/lock ]] || { echo '{"message":{"key":["(PULL_TOKENS_LOCK) has already been taken"]}}' >&2; exit 1; }
    [[ ${fields[0]} == key=PULL_TOKENS_LOCK && ${fields[1]} == value=* ]] || exit 2
    printf '%s' "${fields[1]#value=}" >"$S/lock"
    echo "locked ${fields[1]#value=}" | cut -d ' ' -f 1,2 >>"$S/events"
    # MOCK_LOCK_STOP: the run is stopped (TERM) while GitLab creates the lock.
    [[ -z ${MOCK_LOCK_STOP-} ]] || { kill -TERM "$PPID"; exit 1; }
    [[ -z ${MOCK_LOCK_LOST-} ]] || exit 1 ;;
  "GET projects/"*"/variables"*)
    [[ -z ${MOCK_VARIABLES_FAIL-} ]] || exit 1
    # MOCK_SCOPED_LOCK: a variable of the same key in another environment scope.
    jq -n --arg o "${MOCK_SCOPED_LOCK-}" '[if $o != "" then {key: "PULL_TOKENS_LOCK", environment_scope: "production", value: $o} else empty end]' >"$S/vars"
    if [[ -e $S/lock ]]; then
      jq --rawfile v "$S/lock" '. + [{key: "PULL_TOKENS_LOCK", environment_scope: "*", value: $v}]' "$S/vars"
    else
      cat "$S/vars"
    fi ;;
  "DELETE projects/"*"/variables/PULL_TOKENS_LOCK?filter%5Benvironment_scope%5D=%2A")
    [[ -z ${MOCK_UNLOCK_FAIL-} && -e $S/lock ]] || exit 1
    # MOCK_UNLOCK_STOP: a second Ctrl-C while the run removes its lock.
    [[ -z ${MOCK_UNLOCK_STOP-} ]] || kill -INT "$PPID"
    rm "$S/lock"
    echo unlocked >>"$S/events" ;;
  "GET projects/"*)
    jq -n --arg v "${PROJECT_VISIBILITY:-private}" '{visibility: $v, namespace: {full_path: "thorchain"}}' ;;
  *) echo "mock glab: unhandled $method $path" >&2; exit 2 ;;
esac
EOF

cat >"$ROOT/bin/curl" <<'EOF'
#!/usr/bin/env bash
# Mock curl: node_info and /thorchain/nodes. A URL with "stagenet" serves the stagenet chain;
# http://liar swaps one node's key.
if [[ " $* " == *" -K - "* ]]; then
  # The token check: GitLab refuses tokens marked DEAD, grants no access to tokens marked EMPTY
  # (another project's), and fails to answer for tokens marked FLAKY. FORBIDDEN gets a 403 (an IP
  # block or a proxy).
  echo K >>"$ROOT/state/curl-K.log"
  config=$(cat)
  user=$(sed -n 's/^user = "\(.*\)"$/\1/p' <<<"$config")
  repo=$(sed -n 's/^url = ".*scope=repository:\([^:]*\):pull"$/\1/p' <<<"$config")
  [[ -z ${MOCK_GITLAB_DOWN-} ]] || exit 7
  case $user in
    *DEAD*) printf '{"errors":[{"code":"UNAUTHORIZED"}]}\n401' ;;
    *FLAKY*) printf 'Bad Gateway\n502' ;;
    *FORBIDDEN*) printf 'Forbidden\n403' ;;
    *DENIED*) printf '{"errors":[{"code":"DENIED","message":"access forbidden"}]}\n403' ;;
    *)
      if [[ $user == *EMPTY* ]]; then
        access='[]'
      else
        access="[{\"type\":\"repository\",\"name\":\"$repo\",\"actions\":[\"pull\"]}]"
      fi
      payload=$(printf '{"access":%s}' "$access" | base64 | tr -d '\n=' | tr '+/' '-_')
      printf '{"token":"eyJhbGciOiJSUzI1NiJ9.%s.c2ln"}\n200' "$payload"
      ;;
  esac
  exit 0
fi
url=${*: -1}
# The second node API (THORNODE_API_CHECK) answers with its own height and nodes when the tests
# set them (MOCK2_HEIGHT, state/nodes2.json), and fails the paths matching MOCK2_FAIL.
height=${MOCK_HEIGHT:-1000000}
if [[ $url == http://mock2/* ]]; then
  [[ -z ${MOCK2_FAIL-} || $url != http://mock2/$MOCK2_FAIL ]] || exit 22
  height=${MOCK2_HEIGHT:-$height}
  if [[ $url == */thorchain/nodes && -e $ROOT/state/nodes2.json ]]; then
    cat "$ROOT/state/nodes2.json"
    exit 0
  fi
fi
case $url in
  */cosmos/base/tendermint/v1beta1/node_info)
    network=thorchain-1
    [[ $url == *stagenet* ]] && network=thorchain-stagenet-2
    echo "{\"default_node_info\":{\"network\":\"$network\"}}" ;;
  */cosmos/base/tendermint/v1beta1/blocks/latest)
    echo "{\"block\":{\"header\":{\"height\":\"$height\",\"time\":\"$(date -u -d @1767268800 +%Y-%m-%dT%H:%M:%S).123456789Z\"}}}" ;;
  */cosmos/base/tendermint/v1beta1/blocks/*)
    n=${url##*/}
    # MOCK_SLOW_S makes the measured window that many seconds longer than 6 s a block.
    t=$((1767268800 - (height - n) * 6 - ${MOCK_SLOW_S:-0}))
    echo "{\"block\":{\"header\":{\"height\":\"$n\",\"time\":\"$(date -u -d @$t +%Y-%m-%dT%H:%M:%S).5Z\"}}}" ;;
  http://liar/thorchain/nodes)
    jq '.[0].pub_key_set.secp256k1 = .[1].pub_key_set.secp256k1' "$ROOT/state/nodes.json" ;;
  https://gitlab.com/jwt/auth*) echo '{"token":"registry-token"}' ;;
  https://registry.gitlab.com/v2/*/manifests/*)
    ref=${url##*/manifests/}
    if [[ " $* " == *" -I "* ]]; then
      digest=$(cat "$ROOT/registry/tag-$ref" 2>/dev/null) || exit 22
      printf 'HTTP/2 200\r\ndocker-content-digest: %s\r\n\r\n' "$digest"
    else
      cat "$ROOT/registry/$ref" 2>/dev/null || exit 22
    fi ;;
  https://registry.gitlab.com/v2/*/blobs/*) cat "$ROOT/registry/${url##*/blobs/}" 2>/dev/null || exit 22 ;;
  */thorchain/nodes) cat "$ROOT/state/nodes.json" ;;
  *) exit 22 ;;
esac
EOF

cat >"$ROOT/bin/crane" <<'EOF'
#!/usr/bin/env bash
# Mock crane: copy records the digest under the destination; digest reads it back.
set -euo pipefail
S=$ROOT/state
echo "crane $*" >>"$S/events"
case $1 in
  copy)
    if [[ -n ${MOCK_COPY_FAIL-} && ${3%@*} == "$MOCK_COPY_FAIL" ]]; then echo "Error: PUT $3: DENIED: access forbidden" >&2; exit 1; fi
    digest=${2##*@}
    if [[ -n ${CRANE_CORRUPT-} ]]; then digest=sha256:$(printf '%064d' 0); fi
    printf '%s %s\n' "${3%@*}" "$digest" >>"$S/registry"
    if [[ $3 == registry.gitlab.com/thorchain/thornode-release-pull:* ]]; then echo "${3##*:}" >>"$S/tags"; fi
    # MOCK_LOCK_TAKEN: meanwhile unlock removed the lock and another run took it, with this value.
    [[ -z ${MOCK_LOCK_TAKEN-} ]] || printf '%s' "$MOCK_LOCK_TAKEN" >"$S/lock"
    # MOCK_COPY_STOP: the run is stopped with this signal during the copy.
    [[ -z ${MOCK_COPY_STOP-} ]] || kill -"$MOCK_COPY_STOP" "$PPID"
    ;;
  digest)
    ref=${2%@*}
    # MOCK_CRANE_WARN: the HEAD request failed and crane fell back to GET, saying so on stderr.
    [[ -z ${MOCK_CRANE_WARN-} ]] || echo "2026/11/16 16:40:00 HEAD request failed, falling back on GET: HEAD $ref: unexpected status code 429" >&2
    # MOCK_CRANE_EMPTY: crane succeeds and prints no digest.
    [[ -z ${MOCK_CRANE_EMPTY-} ]] || exit 0
    if [[ -n ${MOCK_CRANE_FAIL-} && $ref == "$MOCK_CRANE_FAIL"* ]]; then echo "Error: GET $ref: UNAUTHORIZED: authentication required" >&2; exit 1; fi
    # A deleted release-pull tag has no digest.
    if [[ $ref == registry.gitlab.com/thorchain/thornode-release-pull:* ]] && ! grep -qx -- "${ref##*:}" "$S/tags" 2>/dev/null; then
      echo "Error: GET $ref: MANIFEST_UNKNOWN: manifest unknown" >&2
      exit 1
    fi
    line=$(grep "^$ref " "$S/registry" | tail -n 1) || { echo "Error: GET $ref: MANIFEST_UNKNOWN: manifest unknown" >&2; exit 1; }
    echo "${line##* }"
    ;;
esac
EOF

cat >"$ROOT/bin/kubectl" <<'EOF'
#!/usr/bin/env bash
# Mock kubectl for setup_pull_secret. exec runs the real pullkey.
set -euo pipefail
S=$ROOT/state
printf '%s\n' "$*" >>"$S/kubectl.log"
[[ $1 == -n ]] && shift 2
case "$1 $2" in
  "get secret")
    if [[ $3 == thornode-private-pull ]]; then
      [[ -n ${MOCK_PULL_SECRET_RELEASE-} ]] || exit 1
      printf '%s' "$MOCK_PULL_SECRET_RELEASE"
      exit 0
    fi
    if [[ -n ${MOCK_K8S_DOWN-} ]]; then
      echo "Unable to connect to the server: dial tcp: i/o timeout" >&2
      exit 1
    fi
    if [[ $3 != thornode-mnemonic || -z ${MOCK_MNEMONIC-} ]]; then
      echo "Error from server (NotFound): secrets \"$3\" not found" >&2
      exit 1
    fi
    [[ $* == *jsonpath* ]] && printf '%s' "$MOCK_MNEMONIC" | base64
    exit 0 ;;
  "get nodes") [[ -n ${MOCK_NO_AMD64-} ]] || echo node/amd64-1 ;;
  "get cosmosfullnode")
    if [[ -n ${MOCK_CFN_FAIL-} ]]; then echo "Unable to connect to the server: dial tcp: i/o timeout" >&2; exit 1; fi
    if [[ -n ${MOCK_CFN_NOTFOUND-} ]]; then
      [[ " $* " != *" --ignore-not-found "* ]] || exit 0
      echo 'Error from server (NotFound): cosmosfullnodes "thornode" not found' >&2
      exit 1
    fi
    [[ -z ${MOCK_CFN_WARN-} ]] || echo 'Warning: cosmos.strange.love/v1 CosmosFullNode is deprecated' >&2
    if [[ " $* " == *" -o json "* ]]; then
      printf '%s\n' "${MOCK_CFN_VERSIONS-}" | jq -R -s '[split("\n")[] | select(. != "") | split(" ") |
        {height: (.[0] | tonumber), image: .[1],
         containers: ([.[2:][] | select(. != "") | split("=") | {(.[0]): (.[1:] | join("="))}] | add // {})}]
        | {spec: {chain: {versions: .}},
           status: (if ($ENV.MOCK_CFN_NOHEIGHT // "") != "" then {} else {height: {"thornode-0": ($ENV.MOCK_CFN_HEIGHT // "28400000" | tonumber)}} end)}'
    else
      echo "mock kubectl: get cosmosfullnode without -o json" >&2
      exit 2
    fi ;;
  "delete secret") echo "kubectl delete secret $3" >>"$S/events" ;;
  "delete pod") echo "kubectl delete pod $3 ${4-}" >>"$S/events" ;;
  "apply --server-side")
    [[ -z ${MOCK_APPLY_FAILS-} ]] || { echo "error: the server could not apply the Secret" >&2; exit 1; }
    cat >"$S/applied.json" ;;
  "apply -f" | "replace -f")
    if [[ -n ${MOCK_NETPOL_FAILS-} ]]; then
      echo 'Error from server (Forbidden): networkpolicies.networking.k8s.io "pullkey-deny-all" is forbidden' >&2
      exit 1
    fi
    # As a real API server: apply keeps the fields it did not set itself (an egress rule added
    # with kubectl edit), replace writes the whole object and needs it to exist.
    if [[ -e $S/networkpolicy.json ]]; then
      [[ $1 == replace ]] && filter='.[1]' || filter='.[0] as $live | .[1] | .spec = $live.spec + .spec'
      jq -s "$filter" "$S/networkpolicy.json" - >"$S/np" && mv "$S/np" "$S/networkpolicy.json"
    else
      [[ $1 == apply ]] || { echo 'Error from server (NotFound): networkpolicies.networking.k8s.io "pullkey-deny-all" not found' >&2; exit 1; }
      cat >"$S/networkpolicy.json"
    fi ;;
  "get networkpolicy")
    if [[ -n ${MOCK_NETPOL_GET_FAILS-} ]]; then
      echo 'Error from server (InternalError): an error on the server ("") has prevented the request from succeeding (get networkpolicies.networking.k8s.io pullkey-deny-all)' >&2
      exit 1
    fi
    if [[ $3 != pullkey-deny-all || ! -e $S/networkpolicy.json ]]; then
      [[ " $* " != *" --ignore-not-found "* ]] || exit 0
      echo "Error from server (NotFound): networkpolicies.networking.k8s.io \"$3\" not found" >&2
      exit 1
    fi
    cat "$S/networkpolicy.json" ;;
  "wait --for=condition=Ready") [[ -z ${MOCK_POD_FAILS-} ]] ;;
  # The maintenance commands (make debug, export-state, hard-reset-thornode).
  "get -n") [[ $4 == cosmosfullnode/thornode && -e $S/cfn.json ]] ;;
  "get pod")
    [[ $3 == thornode-0 && -e $S/pod.json ]] || { echo "mock kubectl: unhandled $*" >&2; exit 2; }
    cat "$S/pod.json" ;;
  "get deployments") [[ ! -e $S/deploy.json ]] || echo midgard ;;
  "get deployment/midgard") cat "$S/deploy.json" ;;
  "get cosmosfullnodes") echo thornode ;;
  "get cosmosfullnode/thornode") cat "$S/cfn.json" ;;
  "patch cosmosfullnodes") printf 'patch %s %s\n' "$3" "$(jq -c .spec.instanceOverrides <<<"$5")" >>"$S/maint.log" ;;
  scale\ *) printf '%s\n' "$*" >>"$S/maint.log" ;;
  "wait --for=delete") ;;
  run\ *)
    echo run >>"$S/maint.log"
    for a in "$@"; do [[ $a == --overrides=* ]] && printf '%s\n' "${a#--overrides=}" >"$S/overrides.json"; done
    [[ " $* " != *" -i "* ]] || { echo "mock kubectl: run must not attach" >&2; exit 2; } ;;
  exec\ -i)
    shift 3 # exec -i <pod>
    [[ $1 == -- && $2 == /pullkey ]] || exit 2
    shift 2
    printf '%s\n' "$*" >"$S/exec-args"
    [[ -z ${MOCK_EXEC_FAILS-} ]] || { echo "error: unable to upgrade connection" >&2; exit 1; }
    exec "$ROOT/bin/pullkey" "$@" ;;
  *) echo "mock kubectl: unhandled $*" >&2; exit 2 ;;
esac
EOF
chmod +x "$ROOT"/bin/*

nodes_json() { # nodes_json [<dog version>] [<tornado version>]
  jq -n --arg a1 "$DOG_ADDR" --arg p1 "$DOG_PUB" --arg a2 "$TORNADO_ADDR" --arg p2 "$TORNADO_PUB" \
    --arg a3 "$BANANA_ADDR" --arg p3 "$BANANA_PUB" --arg v1 "${1:-3.21.5}" --arg v2 "${2:-3.21.5}" '[
      {node_address: $a1, status: "Active", version: $v1, pub_key_set: {secp256k1: $p1}},
      {node_address: $a2, status: "Active", version: $v2, pub_key_set: {secp256k1: $p2}},
      {node_address: $a3, status: "Standby", version: "3.22.0", pub_key_set: {secp256k1: $p3}},
      {node_address: "thor1qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqq", status: "Disabled", pub_key_set: {secp256k1: ""}}
    ]' >"$ROOT/state/nodes.json"
}

# A fixed public version map, so the tests do not depend on what thornode-stack/mainnet.yaml
# holds (a private release in flight, for one).
PUB0="registry.gitlab.com/thorchain/thornode:mainnet-3.20.3@sha256:$(printf '1%.0s' {1..64})"
PUB1="registry.gitlab.com/thorchain/thornode:mainnet-3.21.5@sha256:$(printf '2%.0s' {1..64})"
public_versions() {
  echo "    - height: 0"
  echo "      image: $PUB0"
  echo "      containers:"
  echo "        bifrost: $PUB0"
  echo "    - height: 28366100"
  echo "      image: $PUB1"
  echo "      containers:"
  echo "        bifrost: $PUB1"
}
PUBLIC_VALUES="$ROOT/public.yaml"
printf 'thornode:\n  versions:\n' >"$PUBLIC_VALUES"
public_versions >>"$PUBLIC_VALUES"

# Copies of the repository the scripts run in: repo for pull-tokens.sh, hookrepo (with the real
# thornode-stack charts) for core.sh and check-pullkey-image.sh.
mkdir -p "$ROOT/repo/scripts" "$ROOT/repo/ci/images" "$ROOT/repo/thornode" "$ROOT/repo/thornode-stack"
cp "$REPO/scripts/pull-tokens.sh" "$ROOT/repo/scripts/"
cp -r "$REPO/ci/images/pullkey" "$ROOT/repo/ci/images/"
cp "$REPO/thornode/values.yaml" "$ROOT/repo/thornode/"
cp "$PUBLIC_VALUES" "$ROOT/repo/thornode-stack/mainnet.yaml"
printf '    - height: 1001000\n      image: registry.gitlab.com/thorchain/thornode:mainnet-3.22.0@sha256:%s\n' \
  "$(printf 'a%.0s' {1..64})" >>"$ROOT/repo/thornode-stack/mainnet.yaml"
mkdir -p "$ROOT/hookrepo/scripts" "$ROOT/hookrepo/ci/images"
cp "$REPO/scripts/core.sh" "$REPO/scripts/check-pullkey-image.sh" "$REPO/scripts/verify-pullkey-image.sh" \
  "$REPO/scripts/gitlab.sh" "$ROOT/hookrepo/scripts/"
UNPINNED="registry.gitlab.com/thorchain/devops/node-launcher:pullkey-$(cat "$REPO/ci/images/pullkey/version")"
sed -i.bak "s|^PULLKEY_IMAGE=.*|PULLKEY_IMAGE=\"$UNPINNED\"|" "$ROOT/hookrepo/scripts/core.sh"
printf '#!/usr/bin/env bash\n' >"$ROOT/hookrepo/scripts/menu.sh"
cp -r "$REPO/ci/images/pullkey" "$ROOT/hookrepo/ci/images/"
ln -s "$REPO/thornode-stack" "$ROOT/hookrepo/thornode-stack"

export PATH="$ROOT/bin:$PATH" PULLKEY="$ROOT/bin/pullkey" GLAB="$ROOT/bin/glab" PULL_TOKENS_YES=1
export THORNODE_API=http://mock THORNODE_API_CHECK=http://mock2 PULL_TOKENS_STATE=$ROOT/revocations
EXPIRES=$(date -u -d '+40 days' +%F 2>/dev/null || date -u -v+40d +%F)
AAAA=$(printf 'a%.0s' {1..64})
BBBB=$(printf 'b%.0s' {1..64})
TN_IMAGE="registry.gitlab.com/thorchain/thornode-private:mainnet-3.22.0@sha256:$AAAA"
BF_IMAGE="registry.gitlab.com/thorchain/thornode-private:mainnet-3.22.0-bf@sha256:$BBBB"
S=$ROOT/state
DIR="$ROOT/repo/pull-tokens/mainnet/3.22.0"

reset_state() {
  rm -rf "$S" "$ROOT/repo/pull-tokens" "$ROOT/hookrepo/pull-tokens"
  mkdir -p "$S"
  touch "$S/tags" "$S/registry" "$S/events" "$S/tokens.jsonl" "$S/kubectl.log"
  nodes_json
}

pt() {
  (cd "$ROOT/repo" && ./scripts/pull-tokens.sh "$@")
}
live_count() {
  jq -s '[.[] | select(.revoked | not)] | length' "$S/tokens.jsonl"
}
add_token() { # add_token <name>: a live token created outside this run
  local id
  id=$(jq -s --argjson c "$(cat "$S/next-id" 2>/dev/null || echo 0)" '[(map(.id) | max // 0), $c] | max + 1' "$S/tokens.jsonl")
  echo "$id" >"$S/next-id"
  echo "{\"id\":$id,\"name\":\"$1\",\"expires_at\":\"$EXPIRES\",\"revoked\":false}" >>"$S/tokens.jsonl"
}
list_count() {
  pt list "$@" | wc -l | tr -d ' '
}

# --- pull-tokens.sh: mirror ----------------------------------------------------------------

reset_state
echo old-tag >"$S/tags"
check "issue refuses before mirror" fails_with 'run mirror first' pt issue mainnet 3.22.0 "$EXPIRES"
MOCK_TAGS_FAIL=1 check "issue stops when the tags cannot be listed, and says so" fails_with 'cannot list the tags of thorchain/thornode-release-pull' pt issue mainnet 3.22.0 "$EXPIRES"
CRANE_CORRUPT=1 check "mirror catches a digest mismatch" fails_with 'has digest sha256:0000' pt mirror mainnet 3.22.0 "$TN_IMAGE"
check "mirror refuses an undigested image" fails_with 'must be pinned by @sha256 digest' pt mirror mainnet 3.22.0 registry.gitlab.com/thorchain/thornode-private:mainnet-3.22.0
PROJECT_VISIBILITY=public check "mirror refuses a public pull project" fails_with 'is public: it must be private' pt mirror mainnet 3.22.0 "$TN_IMAGE"
MOCK_ACCESS_TOKEN=1 check "mirror refuses a project with access tokens" fails_with 'has project access tokens' pt mirror mainnet 3.22.0 "$TN_IMAGE"
MOCK_GROUP_DEPLOY_TOKEN=1 check "mirror refuses a group deploy token that reads its registries" fails_with 'has deploy tokens that read every registry in it' pt mirror mainnet 3.22.0 "$TN_IMAGE"
for scope in api read_api read_registry; do
  MOCK_GROUP_ACCESS_TOKEN=$scope check "mirror refuses a group access token that reads its registries ($scope)" fails_with 'access tokens that read every registry' pt mirror mainnet 3.22.0 "$TN_IMAGE"
done
add_token other-token
check "mirror refuses a project with other deploy tokens" fails_with 'has other deploy tokens' pt mirror mainnet 3.22.0 "$TN_IMAGE"
: >"$S/tokens.jsonl" # deleted through the API: GitLab keeps no trace of it
mirror_tty() {       # mirror_tty <answer>: mirror of TN_IMAGE and BF_IMAGE, answered at a terminal
  printf '%s\n' "$1" | script -qec "cd '$ROOT/repo' && ./scripts/pull-tokens.sh mirror mainnet 3.22.0 $TN_IMAGE $BF_IMAGE" /dev/null >"$S/mirror.out" 2>&1
}
mirror_asks() { # the mirror of TN_IMAGE and BF_IMAGE stops for a question, and says <text>
  ! (cd "$ROOT/repo" && no_tty ./scripts/pull-tokens.sh mirror mainnet 3.22.0 "$TN_IMAGE" "$BF_IMAGE" </dev/null >"$S/mirror.out" 2>&1) &&
    grep -q 'needs an answer from a terminal' "$S/mirror.out" && grep -qF -- "$1" "$S/mirror.out"
}
mirror_quiet() { # the mirror of TN_IMAGE and BF_IMAGE goes on without a question
  (cd "$ROOT/repo" && no_tty ./scripts/pull-tokens.sh mirror mainnet 3.22.0 "$TN_IMAGE" "$BF_IMAGE" </dev/null >"$S/mirror.out" 2>&1)
}
check "tokens refused before, now gone without a trace: mirror asks" mirror_asks 'an earlier run refused other tokens'
mirror_tty n || true
check "tokens refused before, a person says not 20 minutes ago: mirror stops, and asks again" bash -c "grep -q aborted '$S/mirror.out' && ! grep -q '^answered ' '$PULL_TOKENS_STATE'"
cp "$PULL_TOKENS_STATE" "$S/state.before"
mirror_tty y || true
check "tokens refused before, a person says 20 minutes ago: the refusal is answered" mirror_quiet
check "answering a refusal only appends to the state file" bash -c "head -c \$(wc -c <'$S/state.before') '$PULL_TOKENS_STATE' | cmp -s - '$S/state.before' && grep -q '^answered thorchain/thornode-release-pull ' '$PULL_TOKENS_STATE'"
add_token other-token
check "a refusal after an answer" fails_with 'has other deploy tokens' pt mirror mainnet 3.22.0 "$TN_IMAGE"
: >"$S/tokens.jsonl"
check "a refusal after an answer: mirror asks again" mirror_asks 'an earlier run refused other tokens'
mirror_tty y || true
echo "refused thorchain/thornode-release-pull" >>"$PULL_TOKENS_STATE" # an earlier version: no id
check "a refusal without an id: mirror asks" mirror_asks 'an earlier run refused other tokens'
mirror_tty y || true
check "a refusal without an id, answered: mirror does not ask again" mirror_quiet
REVOKED_GROUP_DEPLOY='[{"id":41,"name":"group-old","scopes":["read_registry"],"revoked":true,"expired":false,"expires_at":null}]'
MOCK_GROUP_DEPLOY_ALL=$REVOKED_GROUP_DEPLOY check "a group deploy token revoked in GitLab: mirror asks, and names it" mirror_asks group-old
MOCK_GROUP_DEPLOY_ALL=$REVOKED_GROUP_DEPLOY mirror_tty y || true
MOCK_GROUP_DEPLOY_ALL=$REVOKED_GROUP_DEPLOY check "a revocation answered once: mirror does not ask again" mirror_quiet
EXPIRED_AT=$(date -u -d "@$(($(date -u +%s) - 300))" +%Y-%m-%dT%H:%M:%S.000Z 2>/dev/null || date -u -r "$(($(date -u +%s) - 300))" +%Y-%m-%dT%H:%M:%S.000Z)
MOCK_GROUP_DEPLOY_ALL="[{\"id\":42,\"name\":\"group-expired\",\"scopes\":[\"read_registry\"],\"revoked\":false,\"expired\":true,\"expires_at\":\"$EXPIRED_AT\"}]" \
  check "a group deploy token that expired less than 20 minutes ago: mirror waits" fails_with 'expired less than 20 minutes ago' pt mirror mainnet 3.22.0 "$TN_IMAGE" "$BF_IMAGE"
MOCK_GROUP_DEPLOY_ALL='[{"id":43,"name":"group-ci-old","scopes":["read_repository"],"revoked":true,"expired":false,"expires_at":null}]' \
  check "a revoked group deploy token that cannot read registries: mirror does not ask" mirror_quiet
MOCK_PAST_ACCESS_TOKENS='[{"id":31,"name":"old-bot","active":false,"revoked":true,"expires_at":"2099-01-01"}]' \
  check "a project access token revoked in GitLab: mirror asks" mirror_asks old-bot
id=50
for scope in api read_api read_registry; do
  id=$((id + 1))
  MOCK_GROUP_ACCESS_ALL="[{\"id\":$id,\"name\":\"group-bot-$scope\",\"active\":false,\"revoked\":true,\"scopes\":[\"$scope\"],\"expires_at\":\"2099-01-01\"}]" \
    check "a group access token revoked in GitLab ($scope): mirror asks" mirror_asks "group-bot-$scope"
done
MOCK_GROUP_ACCESS_ALL='[{"id":59,"name":"group-repo","active":false,"revoked":true,"scopes":["read_repository"],"expires_at":"2099-01-01"}]' \
  check "a revoked group access token that cannot read registries: mirror does not ask" mirror_quiet
MOCK_PAST_ACCESS_TOKENS='[{"id":32,"name":"older-bot","active":false,"revoked":true,"expires_at":"2020-01-01"}]' \
  check "a token revoked after it expired, long ago: mirror does not ask" mirror_quiet
out=$(MOCK_GROUP_ACCESS_UNREADABLE=1 pt mirror mainnet 3.22.0 "$TN_IMAGE" "$BF_IMAGE" 2>"$S/mirror.err")
check "mirror lists who can read the project" has "$S/mirror.err" "itz (access level 50)"
check "mirror says when it cannot see the group's access tokens" has "$S/mirror.err" "cannot list the access tokens of group thorchain"
check "and that it cannot see recent revocations there" has "$S/mirror.err" "cannot list the access tokens of group thorchain: check by hand that none was revoked or expired"
check "mirror deletes other tags" has "$S/events" "deleted tag old-tag"
check "mirror copies thornode and bifrost" bash -c "grep -qx mainnet-3.22.0 '$S/tags' && grep -qx mainnet-3.22.0-bifrost '$S/tags'"
check "mirror prints the version map entry" grep -q "image: $PULL_REPO:mainnet-3.22.0@sha256:aaaa" <<<"$out"
check "mirror prints the bifrost entry" grep -q "bifrost: $PULL_REPO:mainnet-3.22.0-bifrost@sha256:bbbb" <<<"$out"
for scope in read_repository none; do
  if MOCK_GROUP_ACCESS_TOKEN=$scope pt mirror mainnet 3.22.0 "$TN_IMAGE" "$BF_IMAGE" >/dev/null 2>"$S/mirror.err"; then mirrored=yes; else mirrored=no; fi
  check "a group access token that cannot read registries ($scope) does not stop mirror" bash -c "[[ $mirrored == yes ]] && ! grep -q 'access tokens that read' '$S/mirror.err'"
done

# --- issue -----------------------------------------------------------------------------------

check "issue refuses an expiry before 30 days" fails_with 'expires must be 30 to 60 days out' pt issue mainnet 3.22.0 "$(date -u -d '+10 days' +%F 2>/dev/null || date -u -v+10d +%F)"
check "issue refuses an expiry after 60 days" fails_with 'expires must be 30 to 60 days out' pt issue mainnet 3.22.0 2099-01-01
# A day that does not exist, mostly inside the window as strings (the date check comes first).
LOW=$(date -u -d '+30 days' +%F 2>/dev/null || date -u -v+30d +%F)
NODAY="${LOW:0:7}-32"
calls=$(wc -l <"$S/glab.log")
check "issue refuses an expiry that is not a date, before anything else" bash -c "! (cd '$ROOT/repo' && ./scripts/pull-tokens.sh issue mainnet 3.22.0 $NODAY >'$S/noday.out' 2>&1) &&
  grep -q 'expires is not a date: $NODAY' '$S/noday.out' && [[ \$(wc -l <'$S/glab.log') == $calls ]]"
check "issue has no --standby" fails_with 'unknown option --standby' pt issue mainnet 3.22.0 "$EXPIRES" --standby
THORNODE_API_CHECK='' check "issue needs a second node source" fails_with 'set THORNODE_API_CHECK' pt issue mainnet 3.22.0 "$EXPIRES"
THORNODE_API_CHECK=http://liar check "issue refuses sources that disagree on a key" fails_with 'disagree on the Active nodes or their keys' pt issue mainnet 3.22.0 "$EXPIRES"
THORNODE_API_CHECK=http://stagenet-api check "issue refuses an API of another net" fails_with 'serves thorchain-stagenet-2, not mainnet' pt issue mainnet 3.22.0 "$EXPIRES"
check "nothing issued from bad sources" bash -c "[[ ! -s '$S/tokens.jsonl' ]]"
cp "$S/nodes.json" "$S/nodes.good"
jq '.[0].node_address = "sthor1zf3gsk7edzwl9syyefvfhle37cjtql35nd8hd7"' "$S/nodes.good" >"$S/nodes.json"
calls=$(wc -l <"$S/glab.log")
check "issue refuses a node address of another net" fails_with 'is not a mainnet node address' pt issue mainnet 3.22.0 "$EXPIRES"
jq '.[0].pub_key_set.secp256k1 = "sthorpub1addwnpepqfshsq2y6ejy2ysxmq4gj8n8mzuzyulk9wh4n946jv5w2vpwdn2yuk3j50n"' "$S/nodes.good" >"$S/nodes.json"
check "issue refuses a node key of another net" fails_with 'is not a mainnet node key' pt issue mainnet 3.22.0 "$EXPIRES"
check "... before it takes the lock or writes anything" bash -c "! tail -n +$((calls + 1)) '$S/glab.log' | grep -q -- '-X POST projects/[^ ]*/variables' && [[ ! -e $DIR ]]"
cp "$S/nodes.good" "$S/nodes.json"
(cd "$ROOT/repo" && bash -x ./scripts/pull-tokens.sh issue mainnet 3.22.0 "$EXPIRES" >/dev/null 2>"$S/trace.err") && rc=0 || rc=$?
check "issue switches off bash -x, so no token is traced" bash -c "[[ $rc == 0 ]] && grep -q 'tracing is switched off' '$S/trace.err' && ! grep -q SECRETMARK '$S/trace.err'"
pt issue mainnet 3.22.0 "$EXPIRES" 2>/dev/null
check "issue seals one file per Active node, none for Standby" bash -c "[[ -s $DIR/$DOG_ADDR.enc && -s $DIR/$TORNADO_ADDR.enc && ! -e $DIR/$BANANA_ADDR.enc ]]"
check "issue names tokens per release and node" has "$S/tokens.jsonl" "\"name\":\"pull-mainnet-3.22.0-$DOG_ADDR\""
check "issue sets the expiry" bash -c "[[ \$(jq -s length '$S/tokens.jsonl') == 2 ]] && grep -q '$EXPIRES' '$S/tokens.jsonl'"
check "issue writes the id of each node's token next to its sealed file" bash -c "for a in $DOG_ADDR $TORNADO_ADDR; do
  [[ -s $DIR/\$a.id && \$(cat $DIR/\$a.id) == \$(jq -r --arg n pull-mainnet-3.22.0-\$a 'select(.name == \$n and (.revoked | not)) | .id' '$S/tokens.jsonl') ]] || exit 1
done"
issued() { # the tokens and sealed files issue left
  jq -c '[.id, .name, .revoked]' "$S/tokens.jsonl"
  sha256sum "$DIR"/*.enc "$DIR"/*.id
}
before=$(issued)
calls=$(wc -l <"$S/glab.log")
check "issue runs again" pt issue mainnet 3.22.0 "$EXPIRES"
check "issue again keeps each node's token and sealed file" test "$(issued)" = "$before"
check "issue again creates and revokes no token" bash -c "! tail -n +$((calls + 1)) '$S/glab.log' | grep -qE -- '-X (POST|DELETE) projects/[^ ]*/deploy_tokens'"
# A CRLF checkout (or an editor) writes the id with a CR: still the same token.
printf '%s\r\n' "$(cat "$DIR/$DOG_ADDR.id")" >"$S/dog.id" && cp "$S/dog.id" "$DIR/$DOG_ADDR.id"
calls=$(wc -l <"$S/glab.log")
check "issue reads an id with a CR as that id" pt issue mainnet 3.22.0 "$EXPIRES"
check "... and replaces no token" bash -c "! tail -n +$((calls + 1)) '$S/glab.log' | grep -qE -- '-X (POST|DELETE) projects/[^ ]*/deploy_tokens'"
check "no plaintext token on disk" bash -c "! grep -rq SECRETMARK '$ROOT/repo' '$S/events' '$S/glab.log'"
check "sealed files hold no plaintext" bash -c "! grep -rqE 'SECRETMARK|deploy-token' '$DIR'"
sealed_registry=$(printf '%s\n%s\n' "$DOG_MNEMONIC" "$(cat "$DIR/$DOG_ADDR.enc")" | pullkey open | jq -r '.data[".dockerconfigjson"]' | base64 -d | jq -r '.auths | keys[0]')
check "the token is keyed by the release-pull project path" test "$sealed_registry" = "$PULL_REPO"

cp "$DIR/$DOG_ADDR.enc" "$S/dog.enc"
pt revoke mainnet 3.22.0 "$DOG_ADDR" 2>/dev/null
cp "$S/dog.enc" "$DIR/$DOG_ADDR.enc" # an old file whose token is gone
: >"$S/events"
check "replacing a token drops the old file before the new token exists" bash -c "! (cd '$ROOT/repo' && MOCK_POST_SEES='$DIR/$DOG_ADDR.enc' PULLKEY=/bin/false ./scripts/pull-tokens.sh issue mainnet 3.22.0 $EXPIRES 2>/dev/null) &&
  grep -qx 'post: no file' '$S/events' && ! grep -q 'post: file there' '$S/events' && [[ ! -e $DIR/$DOG_ADDR.enc ]]"
pt issue mainnet 3.22.0 "$EXPIRES" 2>/dev/null
: >"$S/events"
mv "$DIR/$TORNADO_ADDR.enc" "$S/held.enc"
check "a seal failure revokes the new token" bash -c "! (cd '$ROOT/repo' && PULLKEY=/bin/false ./scripts/pull-tokens.sh issue mainnet 3.22.0 $EXPIRES --replace 2>/dev/null) &&
  [[ \$(grep -c '^revoked ' '$S/events') == 2 && \$(jq -s '[.[] | select(.revoked | not)] | length' '$S/tokens.jsonl') == 1 ]] &&
  [[ ! -e $DIR/$TORNADO_ADDR.enc && ! -e $DIR/$TORNADO_ADDR.enc.tmp && ! -e $DIR/$TORNADO_ADDR.id ]]"
check "a seal failure whose revocation fails says so, not that it revoked the token" bash -c "! (cd '$ROOT/repo' && PULLKEY=/bin/false MOCK_DELETE_FAIL_NEW=1 ./scripts/pull-tokens.sh issue mainnet 3.22.0 $EXPIRES >'$S/seal.out' 2>&1) &&
  grep -qF 'cannot seal the token for $TORNADO_ADDR: revoke its token with ./scripts/pull-tokens.sh revoke mainnet 3.22.0 $TORNADO_ADDR' '$S/seal.out' &&
  grep -q 'revoking deploy token [0-9]* (pull-mainnet-3.22.0-$TORNADO_ADDR) failed: list shows whether it is still live' '$S/seal.out' && ! grep -qF '(revoked it)' '$S/seal.out' &&
  [[ \$(jq -s '[.[] | select(.revoked | not)] | length' '$S/tokens.jsonl') == 2 ]]"
LEFT=$(cat "$S/next-id")
pt revoke mainnet 3.22.0 "$TORNADO_ADDR" 2>/dev/null
check "the revoke command it names revokes the token" grep -qx "revoked $LEFT" "$S/events"
# The token exists once its id is known: a failed write of its .id revokes it too.
cat >"$S/pullkey-full" <<EOF
#!/usr/bin/env bash
"$PULLKEY" "\$@" || exit
[[ \$1 != seal ]] || ln -sf /dev/full "$DIR/$TORNADO_ADDR.id"
EOF
chmod +x "$S/pullkey-full"
: >"$S/events"
(cd "$ROOT/repo" && PULLKEY="$S/pullkey-full" ./scripts/pull-tokens.sh issue mainnet 3.22.0 "$EXPIRES" >"$S/idfail.out" 2>&1) && rc=0 || rc=$?
check "a failed write of a token's id revokes the token and leaves no file of it" bash -c "[[ $rc != 0 ]] &&
  grep -qF 'cannot write pull-tokens/mainnet/3.22.0/$TORNADO_ADDR.id (revoked it)' '$S/idfail.out' &&
  [[ \$(grep -c '^revoked ' '$S/events') == 1 && \$(jq -s '[.[] | select(.revoked | not)] | length' '$S/tokens.jsonl') == 1 ]] &&
  [[ ! -e $DIR/$TORNADO_ADDR.enc && ! -e $DIR/$TORNADO_ADDR.enc.tmp && ! -L $DIR/$TORNADO_ADDR.id ]]"
pt issue mainnet 3.22.0 "$EXPIRES" 2>/dev/null
check "issue replaces a node's missing file with a new token" bash -c "[[ -s $DIR/$TORNADO_ADDR.enc && \$(jq -s '[.[] | select(.revoked | not)] | length' '$S/tokens.jsonl') == 2 ]]"
# A mirror of another release between issue's tag check and its tokens: they would pull it.
pt revoke mainnet 3.22.0 "$TORNADO_ADDR" 2>/dev/null
cp "$S/tags" "$S/tags.saved"
: >"$S/events"
MOCK_MIRROR_DURING_ISSUE=mainnet-3.23.0 pt issue mainnet 3.22.0 "$EXPIRES" >"$S/race.out" 2>&1 && rc=0 || rc=$?
check "issue revokes the tokens it created when the project no longer holds only its release" bash -c "[[ $rc != 0 ]] &&
  grep -q 'no longer holds only 3.22.0 (a mirror of another release ran meanwhile?): revoking the 1 tokens this run created' '$S/race.out' &&
  [[ \$(grep -c '^revoked ' '$S/events') == 1 && \$(jq -s '[.[] | select(.revoked | not)] | length' '$S/tokens.jsonl') == 1 ]] &&
  [[ ! -e $DIR/$TORNADO_ADDR.enc && ! -e $DIR/$TORNADO_ADDR.id && -s $DIR/$DOG_ADDR.enc ]]"
cp "$S/tags.saved" "$S/tags"
# Its tags compare as text: mainnet-3x22x0 is not this release.
for other in mainnet-3.22.0-rc1 mainnet-3x22x0; do
  cp "$S/tags.saved" "$S/tags"
  echo "$other" >>"$S/tags"
  calls=$(wc -l <"$S/glab.log")
  check "issue refuses a project that holds another tag too ($other), before it creates a token" bash -c "! (cd '$ROOT/repo' && ./scripts/pull-tokens.sh issue mainnet 3.22.0 $EXPIRES >'$S/race.out' 2>&1) &&
    grep -q 'must hold mainnet-3.22.0 (and mainnet-3.22.0-bifrost, if any) and no other tag: run mirror first' '$S/race.out' &&
    ! tail -n +$((calls + 1)) '$S/glab.log' | grep -q -- '-X POST projects/[^ ]*/deploy_tokens'"
done
cp "$S/tags.saved" "$S/tags"
: >"$S/events"
MOCK_TAGS_FAIL_AFTER_POST=1 pt issue mainnet 3.22.0 "$EXPIRES" >"$S/race.out" 2>&1 && rc=0 || rc=$?
check "issue revokes the tokens it created when it cannot list the tags again, and says so" bash -c "[[ $rc != 0 ]] &&
  grep -q 'cannot list the tags of thorchain/thornode-release-pull to check that it still holds only 3.22.0: revoking the 1 tokens this run created' '$S/race.out' &&
  [[ \$(grep -c '^revoked ' '$S/events') == 1 && \$(jq -s '[.[] | select(.revoked | not)] | length' '$S/tokens.jsonl') == 1 && ! -e $DIR/$TORNADO_ADDR.enc ]]"
rm -f "$S/tags-fail"
pt revoke mainnet 3.22.0 2>/dev/null
: >"$S/events"
MOCK_MIRROR_DURING_ISSUE=mainnet-3.23.0 MOCK_MIRROR_REVOKES=1 pt issue mainnet 3.22.0 "$EXPIRES" >"$S/race.out" 2>&1 && rc=0 || rc=$?
check "issue revokes all its tokens though the mirror revoked one already, and names that one" bash -c "[[ $rc != 0 ]] &&
  [[ \$(grep -c '^mirror revoked ' '$S/events') == 1 && \$(grep -c '^revoked ' '$S/events') == 1 && \$(jq -s '[.[] | select(.revoked | not)] | length' '$S/tokens.jsonl') == 0 ]] &&
  grep -q 'if list still shows their tokens, revoke them with ./scripts/pull-tokens.sh revoke mainnet 3.22.0 <address>: thor1' '$S/race.out' &&
  ! ls $DIR/*.enc >/dev/null 2>&1"
cp "$S/tags.saved" "$S/tags"
calls=$(wc -l <"$S/glab.log")
pt issue mainnet 3.22.0 "$EXPIRES" 2>/dev/null
check "issue goes on once the project holds only its release" bash -c "[[ -s $DIR/$TORNADO_ADDR.enc && -s $DIR/$DOG_ADDR.enc && \$(jq -s '[.[] | select(.revoked | not)] | length' '$S/tokens.jsonl') == 2 ]]"
check "issue locks the project and lists the tags again before its first token, and unlocks it after its last" bash -c "[[ ! -e '$S/lock' && \$(tail -n +$((calls + 1)) '$S/glab.log' |
  sed -n -e 's|^api -X POST projects/[^ ]*/variables .*|lock|p' -e 's|^api --paginate projects/[^ ]*/registry/.*|tags|p' \
    -e 's|^api -X POST projects/[^ ]*/deploy_tokens .*|token|p' -e 's|^api -X DELETE projects/[^ ]*/variables/.*|unlock|p' | uniq | tr '\n' ,) == tags,lock,tags,token,tags,unlock, ]]"

# --- list, revoke -------------------------------------------------------------------------------

add_token "pull-mainnet-3.22.0-rc1-$DOG_ADDR"
check "list matches the release exactly (not 3.22.0-rc1)" test "$(list_count mainnet 3.22.0)" = 2
check "mirror refuses while another release's tokens are live" fails_with 'revoke the tokens of the other release first' pt mirror mainnet 3.22.0 "$TN_IMAGE"
pt revoke mainnet 3.22.0-rc1 2>/dev/null
pt revoke mainnet 3.22.0 "$DOG_ADDR" 2>"$S/revoke.err"
check "revoke one node names the files it removed" grep -qx "=> removed pull-tokens/mainnet/3.22.0/$DOG_ADDR.enc pull-tokens/mainnet/3.22.0/$DOG_ADDR.id: commit that" "$S/revoke.err"
check "revoke one node revokes its token and removes its files" bash -c "[[ \$(cd '$ROOT/repo' && ./scripts/pull-tokens.sh list mainnet 3.22.0 | wc -l) == 1 && ! -e $DIR/$DOG_ADDR.enc && ! -e $DIR/$DOG_ADDR.id && -e $DIR/$TORNADO_ADDR.enc && -e $DIR/$TORNADO_ADDR.id ]]"
pt issue mainnet 3.22.0 "$EXPIRES" 2>/dev/null
check "issue re-issues a revoked node" bash -c "[[ -s $DIR/$DOG_ADDR.enc && \$(cd '$ROOT/repo' && ./scripts/pull-tokens.sh list mainnet 3.22.0 | wc -l) == 2 ]]"
cp "$S/nodes.json" "$S/nodes.active"
jq '.[0].status = "Standby"' "$S/nodes.active" >"$S/nodes.json"
(cd "$ROOT/repo" && no_tty ./scripts/pull-tokens.sh issue mainnet 3.22.0 "$EXPIRES" </dev/null >"$S/churn.out" 2>&1) && rc=0 || rc=$?
check "issue keeps the token of a node no longer Active without an answer (PULL_TOKENS_YES does not answer)" bash -c "[[ $rc == 0 ]] && [[ -e $DIR/$DOG_ADDR.enc && \$(cd '$ROOT/repo' && ./scripts/pull-tokens.sh list mainnet 3.22.0 | wc -l) == 2 ]] && grep -q 'kept them' '$S/churn.out' && grep -q '$DOG_ADDR' '$S/churn.out'"
printf 'y\n' | script -qec "cd '$ROOT/repo' && ./scripts/pull-tokens.sh issue mainnet 3.22.0 $EXPIRES" /dev/null >"$S/churn.out" 2>&1 || true
check "issue revokes the token of a node no longer Active when a person says so, and removes its files" bash -c "[[ ! -e $DIR/$DOG_ADDR.enc && ! -e $DIR/$DOG_ADDR.id && \$(cd '$ROOT/repo' && ./scripts/pull-tokens.sh list mainnet 3.22.0 | wc -l) == 1 ]]"
cp "$S/nodes.active" "$S/nodes.json"
pt issue mainnet 3.22.0 "$EXPIRES" 2>/dev/null
check "revoke --all needs a net" fails_with 'pull-tokens.sh revoke' pt revoke --all
check "usage is printed when run from scripts/" bash -c "(cd '$ROOT/repo/scripts' && ./pull-tokens.sh 2>&1 || true) | grep -q 'pull-tokens.sh issue'"
cp -r "$DIR" "$S/sealed-backup"
rm -r "$DIR"
check "issue refuses to replace live tokens that have no file here" bash -c "! (cd '$ROOT/repo' && $(declare -f no_tty); no_tty ./scripts/pull-tokens.sh issue mainnet 3.22.0 $EXPIRES </dev/null >/dev/null 2>&1) && [[ ! -e $DIR/$DOG_ADDR.enc ]] && [[ \$(jq -s '[.[] | select(.revoked | not)] | length' '$S/tokens.jsonl') == 2 ]]"
pt issue mainnet 3.22.0 "$EXPIRES" --replace 2>/dev/null
check "issue --replace replaces them" bash -c "[[ -s $DIR/$DOG_ADDR.enc && -s $DIR/$TORNADO_ADDR.enc ]]"
# A checkout that missed another one's revoke and re-issue of a node still holds its old files:
# the old .id names the revoked token, so the live one is not that file's.
cp "$DIR/$DOG_ADDR.enc" "$S/dog-old.enc"
cp "$DIR/$DOG_ADDR.id" "$S/dog-old.id"
pt revoke mainnet 3.22.0 "$DOG_ADDR" 2>/dev/null
pt issue mainnet 3.22.0 "$EXPIRES" 2>/dev/null
NEW_DOG=$(cat "$DIR/$DOG_ADDR.id")
cp "$S/dog-old.enc" "$DIR/$DOG_ADDR.enc"
cp "$S/dog-old.id" "$DIR/$DOG_ADDR.id"
calls=$(wc -l <"$S/glab.log")
printf 'n\n' | script -qec "cd '$ROOT/repo' && ./scripts/pull-tokens.sh issue mainnet 3.22.0 $EXPIRES" /dev/null >"$S/stale.out" 2>&1 || true
check "issue does not take a checkout's old file for a node's re-issued token: it asks, as for a missing file" bash -c "[[ $NEW_DOG != \$(cat '$S/dog-old.id') ]] &&
  grep -q '1 nodes have a live token but no sealed file for it' '$S/stale.out' && grep -q 'pull-tokens: aborted' '$S/stale.out' &&
  cmp -s '$DIR/$DOG_ADDR.enc' '$S/dog-old.enc' &&
  ! tail -n +$((calls + 1)) '$S/glab.log' | grep -qE -- '-X (POST|DELETE) projects/[^ ]*/deploy_tokens'"
pt issue mainnet 3.22.0 "$EXPIRES" --replace 2>/dev/null
check "... and --replace replaces that token and its files" bash -c "! cmp -s '$DIR/$DOG_ADDR.enc' '$S/dog-old.enc' &&
  [[ \$(cat '$DIR/$DOG_ADDR.id') != $NEW_DOG && \$(jq -s '[.[] | select(.revoked | not)] | length' '$S/tokens.jsonl') == 2 ]] &&
  grep -qx 'revoked $NEW_DOG' '$S/events'"
THORNODE_API_CHECK=http://mock/other check "the two node APIs must be different hosts" fails_with 'are the same host' pt issue mainnet 3.22.0 "$EXPIRES"
check "the same host on another port, with a user, in upper case: still the same host" bash -c "(cd '$ROOT/repo' && THORNODE_API_CHECK=https://u:p@MOCK.:8443/other ./scripts/pull-tokens.sh issue mainnet 3.22.0 $EXPIRES 2>&1 || true) | grep -q 'same host'"

# --- publish -------------------------------------------------------------------------------------

check "publish refuses a digest that is not the private tag's" fails_with ', not sha256:ffff' pt publish mainnet 3.22.0 "sha256:$(printf 'f%.0s' {1..64})" "sha256:$BBBB" --coordinated
check "publish needs the bifrost digest when bifrost has its own tag" fails_with 'mainnet-3.22.0-bifrost is sha256:' pt publish mainnet 3.22.0 "sha256:$AAAA" --coordinated
nodes_json 3.22.0 3.21.5
check "publish (patch) refuses while half or fewer Active nodes run the release" fails_with '1 of 2 Active nodes run 3.22.0' pt publish mainnet 3.22.0 "sha256:$AAAA" "sha256:$BBBB"
check "nothing published before the majority" bash -c "! grep -q '^registry.gitlab.com/thorchain/thornode:' '$S/registry'"
nodes_json 3.22.0-rc1 3.22.0-rc2
check "publish (patch): release candidates do not count for the final release" fails_with '0 of 2 Active nodes run 3.22.0' pt publish mainnet 3.22.0 "sha256:$AAAA" "sha256:$BBBB"
# Each node API decides on its own: the second one can stop a publish the first one allows.
nodes_json 3.21.5 3.21.5
mv "$S/nodes.json" "$S/nodes2.json"
nodes_json 3.22.0 3.22.1
check "publish (patch) refuses when the second API reports no majority" fails_with '0 of 2 Active nodes run 3.22.0 at http://mock2' pt publish mainnet 3.22.0 "sha256:$AAAA" "sha256:$BBBB"
rm "$S/nodes2.json"
MOCK2_FAIL=thorchain/nodes check "publish (patch) refuses when the second API cannot be read" fails_with 'cannot read node versions from http://mock2' pt publish mainnet 3.22.0 "sha256:$AAAA" "sha256:$BBBB"
MOCK2_HEIGHT=998000 check "publish --coordinated refuses when the second API is more than 125 minutes before the height" fails_with 'min away at http://mock2' pt publish mainnet 3.22.0 "sha256:$AAAA" "sha256:$BBBB" --coordinated
MOCK2_HEIGHT=1002000 check "publish --coordinated refuses when the second API is past the height" fails_with 'latest 1002000 at http://mock2' pt publish mainnet 3.22.0 "sha256:$AAAA" "sha256:$BBBB" --coordinated
MOCK2_FAIL='cosmos/base/tendermint/v1beta1/blocks/latest' check "publish --coordinated refuses when the second API cannot be read" fails_with 'cannot read the latest block from http://mock2' pt publish mainnet 3.22.0 "sha256:$AAAA" "sha256:$BBBB" --coordinated
check "nothing published when the second API refuses" bash -c "! grep -q '^registry.gitlab.com/thorchain/thornode:' '$S/registry'"
out=$(pt publish mainnet 3.22.0 "sha256:$AAAA" "sha256:$BBBB" 2>/dev/null)
check "publish (patch) goes once a majority runs the release" bash -c "grep -q '^registry.gitlab.com/thorchain/thornode:mainnet-3.22.0 sha256:$AAAA' '$S/registry' &&
  grep -q '^registry.gitlab.com/thorchain/thornode:mainnet-3.22.0-bifrost sha256:$BBBB' '$S/registry'"
check "publish also tags each digest immutably" bash -c "grep -q '^registry.gitlab.com/thorchain/thornode:mainnet-3.22.0-${AAAA:0:12} sha256:$AAAA' '$S/registry' &&
  grep -q '^registry.gitlab.com/thorchain/thornode:mainnet-3.22.0-bifrost-${BBBB:0:12} sha256:$BBBB' '$S/registry'"
check "publish prints the public entry with bifrost" bash -c "grep -qx '      image: registry.gitlab.com/thorchain/thornode:mainnet-3.22.0@sha256:$AAAA' <<<'$out' &&
  grep -qx '        bifrost: registry.gitlab.com/thorchain/thornode:mainnet-3.22.0-bifrost@sha256:$BBBB' <<<'$out'"
nodes_json
# The mock makes a block every 6 seconds: 1251 blocks are 125.1 minutes, 1250 are 125.
MOCK_HEIGHT=999749 check "publish --coordinated refuses more than 125 minutes before the height (H-2h, and 5 minutes for the estimate)" fails_with 'publish --coordinated runs from 125 min before the height (H-2h, and 5 min for the estimate): 1001000 is still about 126 min away at http://mock' pt publish mainnet 3.22.0 "sha256:$AAAA" "sha256:$BBBB" --coordinated
MOCK_SLOW_S=4 MOCK_HEIGHT=999750 check "publish --coordinated estimates with the measured time, not the rate it shows (6.004 s/block, shown 6.00: 1250 blocks are 125.08 minutes)" fails_with 'still about 126 min away' pt publish mainnet 3.22.0 "sha256:$AAAA" "sha256:$BBBB" --coordinated
check "... and its progress line gives the same time" bash -c "(cd '$ROOT/repo' && MOCK_HEIGHT=999749 ./scripts/pull-tokens.sh publish mainnet 3.22.0 sha256:$AAAA sha256:$BBBB --coordinated 2>&1 || true) |
  grep -q 'latest 999749 at http://mock: about 126 min to go'"
MOCK_HEIGHT=1002000 check "publish --coordinated refuses a height already passed (a patch release)" fails_with 'is already passed' pt publish mainnet 3.22.0 "sha256:$AAAA" "sha256:$BBBB" --coordinated
nodes_json 3.22.0 3.22.0
MOCK_CRANE_FAIL=registry.gitlab.com/thorchain/thornode: check "publish stops when it cannot read a public tag, rather than taking it for absent" fails_with 'cannot read registry.gitlab.com/thorchain/thornode:mainnet-3.22.0' pt publish mainnet 3.22.0 "sha256:$AAAA" "sha256:$BBBB"
check "a mainnet publish always needs the second API, and does not offer PULL_TOKENS_SINGLE_SOURCE" bash -c "out=\$(cd '$ROOT/repo' && THORNODE_API_CHECK='' PULL_TOKENS_SINGLE_SOURCE=1 ./scripts/pull-tokens.sh publish mainnet 3.22.0 sha256:$AAAA sha256:$BBBB 2>&1) && exit 1; [[ \$out == *'a mainnet publish needs THORNODE_API_CHECK'* && \$out != *'PULL_TOKENS_SINGLE_SOURCE=1'* ]]"
nodes_json
cp "$ROOT/repo/thornode-stack/mainnet.yaml" "$S/mainnet.withheight"
grep -v -e 'height: 1001000' -e "mainnet-3.22.0@sha256:$AAAA" "$S/mainnet.withheight" >"$ROOT/repo/thornode-stack/mainnet.yaml"
check "publish --coordinated refuses a release without an upgrade height" fails_with 'has no upgrade height for 3.22.0' pt publish mainnet 3.22.0 "sha256:$AAAA" "sha256:$BBBB" --coordinated
cp "$S/mainnet.withheight" "$ROOT/repo/thornode-stack/mainnet.yaml"
check "publish --coordinated needs no majority 125 minutes before the height" bash -c "cd '$ROOT/repo' && MOCK_HEIGHT=999750 ./scripts/pull-tokens.sh publish mainnet 3.22.0 sha256:$AAAA sha256:$BBBB --coordinated >/dev/null 2>&1"
check "... nor 100 minutes before it, with the digests already public" bash -c "cd '$ROOT/repo' && ./scripts/pull-tokens.sh publish mainnet 3.22.0 sha256:$AAAA sha256:$BBBB --coordinated 2>&1 |
  grep -q 'about 100 min to go at 6.00s/block'"
echo "registry.gitlab.com/thorchain/thornode:mainnet-3.22.0 sha256:$(printf 'f%.0s' {1..64})" >>"$S/registry"
check "publish refuses a different existing public digest" fails_with 'already exists with sha256:ffff' pt publish mainnet 3.22.0 "sha256:$AAAA" "sha256:$BBBB" --coordinated
# A Bifrost-only patch: the public THORNode image of 3.22.0, and a bifrost image not public yet.
cp "$S/registry" "$S/registry.saved"
grep -v '^registry.gitlab.com/thorchain/thornode:mainnet-3.22.0' "$S/registry.saved" >"$S/registry" || true
echo "registry.gitlab.com/thorchain/thornode:mainnet-3.22.0 sha256:$AAAA" >>"$S/registry"
nodes_json 3.22.0 3.22.0
check "publish refuses a Bifrost-only patch, though a majority reports the release, and points to the manual copy" fails_with 'only bifrost changed: a Bifrost-only patch has no adoption signal, so publish refuses it. It goes public by the manual copy in docs/Private-Image-Pull.md' pt publish mainnet 3.22.0 "sha256:$AAAA" "sha256:$BBBB"
check "publish --coordinated refuses a Bifrost-only patch too" fails_with 'only bifrost changed' pt publish mainnet 3.22.0 "sha256:$AAAA" "sha256:$BBBB" --coordinated
nodes_json 3.21.5 3.21.5
MOCK_HEIGHT=1002000 check "a Bifrost-only patch is refused as one before the node checks" fails_with 'only bifrost changed' pt publish mainnet 3.22.0 "sha256:$AAAA" "sha256:$BBBB" --coordinated
nodes_json 3.22.0 3.22.0
check "nothing of a Bifrost-only patch goes public" bash -c "! grep -q '^registry.gitlab.com/thorchain/thornode:mainnet-3.22.0-bifrost' '$S/registry'"
# A publish cut short after the THORNode tag: bifrost went first, so the re-run goes on.
grep -v '^registry.gitlab.com/thorchain/thornode:mainnet-3.22.0' "$S/registry.saved" >"$S/registry" || true
MOCK_COPY_FAIL="registry.gitlab.com/thorchain/thornode:mainnet-3.22.0-${AAAA:0:12}" check "publish stops when a copy fails" fails_with "cannot copy registry.gitlab.com/thorchain/thornode-release-pull:mainnet-3.22.0@sha256:$AAAA" pt publish mainnet 3.22.0 "sha256:$AAAA" "sha256:$BBBB"
check "a publish cut short after the THORNode tag is not taken for a Bifrost-only patch: the re-run goes on" pt publish mainnet 3.22.0 "sha256:$AAAA" "sha256:$BBBB"
MOCK_CRANE_WARN=1 check "publish takes the digest crane prints, not a warning beside it" pt publish mainnet 3.22.0 "sha256:$AAAA" "sha256:$BBBB"
MOCK_CRANE_EMPTY=1 check "a digest crane does not print is unreadable, not missing" fails_with 'cannot read thorchain/thornode-release-pull:mainnet-3.22.0' pt publish mainnet 3.22.0 "sha256:$AAAA" "sha256:$BBBB"
cp "$S/registry.saved" "$S/registry"
nodes_json

# --- re-mirror, listing failures ---------------------------------------------------------------

LIVE_TOKENS=$(cat "$S/tokens.jsonl")
echo "{\"id\":99,\"name\":\"pull-mainnet-3.21.0-$DOG_ADDR\",\"expires_at\":\"$EXPIRES\",\"revoked\":true}" >"$S/tokens.jsonl"
# The revocations made here so far are old: mirror must stop at the question, not the wait.
awk '$1 == "deleted" { $4 = 0 } 1' "$ROOT/revocations" >"$S/revocations" && mv "$S/revocations" "$ROOT/revocations"
check "mirror asks before reusing the project after another release's tokens were revoked" fails_with 'aborted: this needs an answer from a terminal' \
  bash -c "cd '$ROOT/repo' && $(declare -f no_tty); no_tty ./scripts/pull-tokens.sh mirror mainnet 3.22.0 $TN_IMAGE </dev/null"
echo "thorchain/thornode-release-pull 99" >"$ROOT/revocations"
check "mirror asks once per revocation" bash -c "cd '$ROOT/repo' && $(declare -f no_tty); no_tty ./scripts/pull-tokens.sh mirror mainnet 3.22.0 $TN_IMAGE </dev/null >/dev/null 2>&1"
: >"$S/tokens.jsonl"
MOCK_TAGS_FAIL=1 check "mirror stops when the tags cannot be listed" fails_with 'cannot list the tags' pt mirror mainnet 3.22.0 "$TN_IMAGE"
pt mirror mainnet 3.22.0 "$TN_IMAGE" >/dev/null 2>&1
check "re-mirroring with one shared image drops the separate bifrost tag" bash -c "grep -qx mainnet-3.22.0 '$S/tags' && ! grep -qx mainnet-3.22.0-bifrost '$S/tags'"
add_token "pull-mainnet-3.21.0-$DOG_ADDR"
pt revoke mainnet 3.21.0 >/dev/null 2>&1
check "revoke keeps the time of the deletion, since GitLab no longer lists the token" bash -c "grep -q '^deleted thorchain/thornode-release-pull [0-9]* [0-9]* pull-mainnet-3.21.0-$DOG_ADDR\$' '$ROOT/revocations' && ! grep -q 3.21.0 '$S/tokens.jsonl'"
check "mirror waits 20 minutes after revoking another release's tokens" fails_with 'revoked less than 20 minutes ago' pt mirror mainnet 3.22.0 "$TN_IMAGE"
awk '$1 == "deleted" { $4 -= 960 } 1' "$ROOT/revocations" >"$S/revocations" && mv "$S/revocations" "$ROOT/revocations"
check "mirror still waits 16 minutes after: the registry takes a bearer token 60 seconds past its 15" fails_with 'revoked less than 20 minutes ago, and registry tokens minted before may still be valid: mirror again in 4 minutes' pt mirror mainnet 3.22.0 "$TN_IMAGE"
awk '$1 == "deleted" { $4 -= 240 } 1' "$ROOT/revocations" >"$S/revocations" && mv "$S/revocations" "$ROOT/revocations"
check "mirror goes on 20 minutes after" pt mirror mainnet 3.22.0 "$TN_IMAGE"
echo "deleted thorchain/thornode-release-pull 77 $(($(date -u +%s) + 3600)) pull-mainnet-3.21.0-$DOG_ADDR" >>"$ROOT/revocations"
check "a revocation time ahead of this clock waits 20 minutes, not longer" fails_with 'mirror again in 20 minutes' pt mirror mainnet 3.22.0 "$TN_IMAGE"
awk '$1 == "deleted" { $4 = 0 } 1' "$ROOT/revocations" >"$S/revocations" && mv "$S/revocations" "$ROOT/revocations"
add_token "pull-mainnet-3.22.0-rc1-$DOG_ADDR"
pt revoke mainnet 3.22.0-rc1 >/dev/null 2>&1
check "mirror of a final release waits 20 minutes after revoking its release candidate's tokens" fails_with 'revoked less than 20 minutes ago' pt mirror mainnet 3.22.0 "$TN_IMAGE"
awk '$1 == "deleted" { $4 = 0 } 1' "$ROOT/revocations" >"$S/revocations" && mv "$S/revocations" "$ROOT/revocations"
echo "deleted thorchain/thornode-release-pull 88 $(date -u +%s) pull-mainnet-3.22.0-$DOG_ADDR" >>"$ROOT/revocations"
check "mirror does not wait after revoking a token of the same release" pt mirror mainnet 3.22.0 "$TN_IMAGE"
: >"$S/events"
MOCK_ISSUE_DURING_MIRROR="pull-mainnet-3.21.0-$DOG_ADDR" pt mirror mainnet 3.22.0 "$TN_IMAGE" >"$S/mirror.out" 2>&1 && rc=0 || rc=$?
check "mirror revokes a token of another release created while it ran, copies nothing and stops" bash -c "[[ $rc != 0 ]] &&
  grep -q 'tokens of another release were created while this mirror ran (an issue run?): revoking them' '$S/mirror.out' &&
  grep -q 'mirror again in 20 minutes' '$S/mirror.out' && grep -qx 'revoked 900' '$S/events' && ! grep -q '^crane copy ' '$S/events' &&
  ! grep -q 3.21.0 '$S/tokens.jsonl'"
check "mirror then waits the 20 minutes" fails_with 'revoked less than 20 minutes ago' pt mirror mainnet 3.22.0 "$TN_IMAGE"
awk '$1 == "deleted" { $4 = 0 } 1' "$ROOT/revocations" >"$S/revocations" && mv "$S/revocations" "$ROOT/revocations"
add_token "pull-mainnet-3.21.0-$DOG_ADDR"
pt revoke mainnet 3.21.0 >/dev/null 2>&1
check "a revocation counts once, though it has a record before and after its request" fails_with ': 1 tokens of another release were revoked' pt mirror mainnet 3.22.0 "$TN_IMAGE"
awk '$1 == "deleted" { $4 = 0 } 1' "$ROOT/revocations" >"$S/revocations" && mv "$S/revocations" "$ROOT/revocations"
add_token "pull-mainnet-3.21.0-$DOG_ADDR"
MOCK_DELETE_SLOW=1 pt revoke mainnet 3.21.0 >/dev/null 2>&1
check "mirror times a revocation from GitLab's answer: a request answered 30 minutes after it was sent still waits" fails_with 'revoked less than 20 minutes ago' pt mirror mainnet 3.22.0 "$TN_IMAGE"
awk '$1 == "deleted" { $4 = 0 } 1' "$ROOT/revocations" >"$S/revocations" && mv "$S/revocations" "$ROOT/revocations"
add_token "pull-mainnet-3.21.0-$DOG_ADDR"
MOCK_DELETE_STOP=1 check "revoke stopped during the request stops" fails pt revoke mainnet 3.21.0
check "a revocation stopped during its request is timed from the stop" fails_with 'revoked less than 20 minutes ago' pt mirror mainnet 3.22.0 "$TN_IMAGE"
awk '$1 == "deleted" { $4 = 0 } 1' "$ROOT/revocations" >"$S/revocations" && mv "$S/revocations" "$ROOT/revocations"
add_token "pull-mainnet-3.21.0-$DOG_ADDR"
MOCK_DELETE_FAIL=1 check "a failed revocation fails revoke" fails_with 'failed: list shows whether it is still live' pt revoke mainnet 3.21.0
check "a failed revocation is recorded before and after its request" bash -c "[[ \$(awk '\$1 == \"deleted\" && \$4 > 0' '$ROOT/revocations' | wc -l) -eq 2 ]]"
pt revoke mainnet 3.21.0 >/dev/null 2>&1
awk '$1 == "deleted" { $4 = 0 } 1' "$ROOT/revocations" >"$S/revocations" && mv "$S/revocations" "$ROOT/revocations"
TOKENS_BEFORE=$(cat "$S/tokens.jsonl")
expired_token() { # expired_token <id> <name> <seconds ago> <revoked>: a token as GitLab lists it
  local at
  at=$(($(date -u +%s) - $3))
  at=$(date -u -d "@$at" +%Y-%m-%dT%H:%M:%S.000Z 2>/dev/null || date -u -r "$at" +%Y-%m-%dT%H:%M:%S.000Z)
  echo "{\"id\":$1,\"name\":\"$2\",\"expires_at\":\"$at\",\"revoked\":$4}" >>"$S/tokens.jsonl"
}
expired_token 201 "pull-mainnet-3.21.0-$DOG_ADDR" 300 false
check "mirror waits 20 minutes after a token of another release expired" fails_with 'expired less than 20 minutes ago, and registry tokens minted before may still be valid: mirror again in 15 minutes' pt mirror mainnet 3.22.0 "$TN_IMAGE"
printf '%s\n' "$TOKENS_BEFORE" >"$S/tokens.jsonl"
expired_token 207 "pull-mainnet-3.21.0-$DOG_ADDR" 960 false
check "mirror still waits 16 minutes after a token of another release expired" fails_with 'expired less than 20 minutes ago, and registry tokens minted before may still be valid: mirror again in 4 minutes' pt mirror mainnet 3.22.0 "$TN_IMAGE"
printf '%s\n' "$TOKENS_BEFORE" >"$S/tokens.jsonl"
expired_token 208 "pull-mainnet-3.21.0-$DOG_ADDR" 960 true
cp "$PULL_TOKENS_STATE" "$S/state.before"
printf 'n\n' | script -qec "cd '$ROOT/repo' && ./scripts/pull-tokens.sh mirror mainnet 3.22.0 $TN_IMAGE" /dev/null >"$S/mirror.out" 2>&1 || true
check "a revoked token of another release that expired 16 minutes ago: mirror asks whether it was revoked 20 minutes ago" bash -c "
  grep -q 'were these revoked more than 20 minutes ago?' '$S/mirror.out' && grep -q 'pull-tokens: aborted' '$S/mirror.out' &&
  ! grep -q 'needs an answer from a terminal' '$S/mirror.out' && ! grep -q 'Copying' '$S/mirror.out'"
check "... and answered no, it keeps no answer" cmp -s "$PULL_TOKENS_STATE" "$S/state.before"
printf '%s\n' "$TOKENS_BEFORE" >"$S/tokens.jsonl"
expired_token 202 "pull-mainnet-3.21.0-$DOG_ADDR" -60 false
MOCK_GITLAB_AHEAD=120 check "a token GitLab no longer lists as active, though this clock is behind: mirror waits 20 minutes, not longer" fails_with 'expired less than 20 minutes ago, and registry tokens minted before may still be valid: mirror again in 20 minutes' pt mirror mainnet 3.22.0 "$TN_IMAGE"
printf '%s\n' "$TOKENS_BEFORE" >"$S/tokens.jsonl"
expired_token 203 "pull-mainnet-3.21.0-$DOG_ADDR" 300 true
check "a revoked token of another release that expired less than 20 minutes ago: mirror asks" bash -c "! (cd '$ROOT/repo' && $(declare -f no_tty); no_tty ./scripts/pull-tokens.sh mirror mainnet 3.22.0 $TN_IMAGE </dev/null >'$S/mirror.out' 2>&1) &&
  grep -q 'needs an answer from a terminal' '$S/mirror.out'"
printf '%s\n' "$TOKENS_BEFORE" >"$S/tokens.jsonl"
expired_token 204 "pull-mainnet-3.21.0-$DOG_ADDR" 1260 false
expired_token 205 "pull-mainnet-3.21.0-$DOG_ADDR" 1260 true
expired_token 206 "pull-mainnet-3.22.0-$DOG_ADDR" 300 false
check "mirror goes on, without asking, 20 minutes after tokens of another release expired, revoked or not, and after one of this release" bash -c "cd '$ROOT/repo' && $(declare -f no_tty); no_tty ./scripts/pull-tokens.sh mirror mainnet 3.22.0 $TN_IMAGE </dev/null >/dev/null 2>&1"
printf '%s\n' "$TOKENS_BEFORE" >"$S/tokens.jsonl"
add_token "pull-mainnet-3.22.0-$DOG_ADDR"
TN2_IMAGE="registry.gitlab.com/thorchain/thornode-private:mainnet-3.22.0@sha256:$(printf 'c%.0s' {1..64})"
check "mirror asks before replacing an image that nodes with a token may run" bash -c "! (cd '$ROOT/repo' && $(declare -f no_tty); no_tty ./scripts/pull-tokens.sh mirror mainnet 3.22.0 $TN2_IMAGE </dev/null >'$S/mirror.out' 2>&1) &&
  grep -q 'must make update to the new entry' '$S/mirror.out' && [[ \$(crane digest registry.gitlab.com/thorchain/thornode-release-pull:mainnet-3.22.0) == sha256:$AAAA ]]"
check "mirror of the same build does not ask, tokens or not" bash -c "cd '$ROOT/repo' && $(declare -f no_tty); no_tty ./scripts/pull-tokens.sh mirror mainnet 3.22.0 $TN_IMAGE </dev/null >/dev/null 2>&1"
MOCK_CRANE_WARN=1 check "a crane warning beside the digest is not taken for another build" bash -c "cd '$ROOT/repo' && $(declare -f no_tty); no_tty ./scripts/pull-tokens.sh mirror mainnet 3.22.0 $TN_IMAGE </dev/null >/dev/null 2>&1"
MOCK_CRANE_FAIL=registry.gitlab.com/thorchain/thornode-release-pull: check "mirror stops when it cannot read what the tag holds, tokens out" fails_with 'cannot read thorchain/thornode-release-pull:mainnet-3.22.0' pt mirror mainnet 3.22.0 "$TN2_IMAGE"
: >"$S/tokens.jsonl"

# --- the lock ------------------------------------------------------------------------------------

: >"$S/events"
echo mainnet-3.21.0 >>"$S/tags"
pt mirror mainnet 3.22.0 "$TN_IMAGE" >/dev/null 2>&1
check "mirror locks the project before it changes it, and unlocks it when done" bash -c "[[ ! -e '$S/lock' &&
  \$(grep -e '^locked ' -e '^deleted tag ' -e '^crane copy ' -e '^unlocked' '$S/events' | cut -d ' ' -f 1,2 | uniq | tr '\n' ,) == 'locked mirror,deleted tag,crane copy,unlocked,' ]]"
OTHER_RUN='issue since 2026-11-18T19:00:00Z on other (pid 7)'
printf '%s' "$OTHER_RUN" >"$S/lock"
: >"$S/events"
check "mirror stops while another run holds the lock, and names it" fails_with "another run is changing thorchain/thornode-release-pull ($OTHER_RUN): run again once it is done. A run that was killed leaves the lock: ./scripts/pull-tokens.sh unlock mainnet" \
  pt mirror mainnet 3.22.0 "$TN_IMAGE" "$BF_IMAGE"
check "... and changes nothing, nor that lock" bash -c "! grep -q -e '^deleted tag ' -e '^crane copy ' -e '^revoked ' '$S/events' && [[ \$(cat '$S/lock') == '$OTHER_RUN' ]]"
calls=$(wc -l <"$S/glab.log")
check "issue stops while another run holds the lock" fails_with "another run is changing thorchain/thornode-release-pull ($OTHER_RUN)" pt issue mainnet 3.22.0 "$EXPIRES"
check "... before it creates a token, and leaves that lock" bash -c "! tail -n +$((calls + 1)) '$S/glab.log' | grep -q -e '-X POST projects/[^ ]*/deploy_tokens' && [[ \$(cat '$S/lock') == '$OTHER_RUN' ]]"
check "revoke does not wait for the lock" pt revoke mainnet 3.19.0
check "unlock asks a person, and without an answer leaves the lock" bash -c "! (cd '$ROOT/repo' && $(declare -f no_tty); no_tty ./scripts/pull-tokens.sh unlock mainnet </dev/null >'$S/unlock.out' 2>&1) &&
  grep -qF 'thorchain/thornode-release-pull is locked: $OTHER_RUN' '$S/unlock.out' && grep -q 'needs an answer from a terminal' '$S/unlock.out' && [[ -e '$S/lock' ]]"
# A run takes the lock while the person answers (the stale one went meanwhile): the lock changes
# once unlock asks, and only then comes the answer.
: >"$S/unlock.out"
# shellcheck disable=SC2094 # the answer waits for the question unlock writes there
{
  wait_for 'Remove the lock?' "$S/unlock.out" || touch "$S/no-prompt"
  printf '%s' 'mirror since 2026-11-18T19:10:00Z on third (pid 9)' >"$S/lock"
  printf 'y\n'
} | script -qec "cd '$ROOT/repo' && ./scripts/pull-tokens.sh unlock mainnet" /dev/null >"$S/unlock.out" 2>&1 || true
check "unlock leaves a lock that changed while the person answered" bash -c "[[ ! -e '$S/no-prompt' ]] && grep -qF 'thorchain/thornode-release-pull is locked: $OTHER_RUN' '$S/unlock.out' &&
  grep -q 'the lock of thorchain/thornode-release-pull changed meanwhile: left it' '$S/unlock.out' && [[ \$(cat '$S/lock') == *third* ]]"
printf 'y\n' | script -qec "cd '$ROOT/repo' && ./scripts/pull-tokens.sh unlock mainnet" /dev/null >"$S/unlock.out" 2>&1 || true
check "unlock removes the lock once a person answers y" bash -c "[[ ! -e '$S/lock' ]] && grep -q 'unlocked thorchain/thornode-release-pull' '$S/unlock.out'"
check "unlock of an unlocked project says so" bash -c "set -o pipefail; cd '$ROOT/repo' && ./scripts/pull-tokens.sh unlock mainnet 2>&1 | grep -q 'thorchain/thornode-release-pull is not locked'"
MOCK_VARIABLES_FAIL=1 check "unlock stops when the variables cannot be read" fails_with 'cannot read the CI/CD variables of thorchain/thornode-release-pull' pt unlock mainnet
: >"$S/events"
calls=$(wc -l <"$S/glab.log")
MOCK_LOCK_FAIL=1 check "mirror stops when GitLab will not create the lock, and says why" fails_with 'cannot lock thorchain/thornode-release-pull with its CI/CD variable PULL_TOKENS_LOCK (it needs Maintainer, with Repository and CI/CD on)' pt mirror mainnet 3.22.0 "$TN_IMAGE"
check "... after a second try" bash -c "[[ \$(tail -n +$((calls + 1)) '$S/glab.log' | grep -c -- '-X POST projects/[^ ]*/variables ') == 2 ]]"
MOCK_LOCK_FAIL=1 MOCK_VARIABLES_FAIL=1 check "mirror stops when the variables cannot be read either" fails_with 'cannot lock thorchain/thornode-release-pull with its CI/CD variable PULL_TOKENS_LOCK: cannot read its CI/CD variables' pt mirror mainnet 3.22.0 "$TN_IMAGE"
check "... before it changes anything" bash -c "! grep -q -e '^deleted tag ' -e '^crane copy ' '$S/events'"
MOCK_LOCK_LOST=1 check "a lock GitLab created, though its answer was lost, is this run's" pt mirror mainnet 3.22.0 "$TN_IMAGE"
check "... and goes at the end" test ! -e "$S/lock"
MOCK_LOCK_RELEASED=1 check "a lock its run removed after this run asked: the second try takes it" pt mirror mainnet 3.22.0 "$TN_IMAGE"
MOCK_SCOPED_LOCK='a variable of another scope' check "a variable of the same key in another environment scope is not the lock" pt mirror mainnet 3.22.0 "$TN_IMAGE"
check "... and stays" bash -c "[[ ! -e '$S/lock' ]] && grep -q 'variables/PULL_TOKENS_LOCK?filter%5Benvironment_scope%5D=%2A' '$S/glab.log'"
: >"$S/events"
MOCK_LOCK_STOP=1 pt mirror mainnet 3.22.0 "$TN_IMAGE" >/dev/null 2>&1 && rc=0 || rc=$?
check "a run stopped while GitLab creates its lock removes it" bash -c "[[ $rc == 143 && ! -e '$S/lock' ]] && grep -qx unlocked '$S/events'"
MOCK_UNLOCK_STOP=1 check "a signal while the run removes its lock does not cut that short" pt mirror mainnet 3.22.0 "$TN_IMAGE"
check "... the lock is gone" test ! -e "$S/lock"
MOCK_COPY_FAIL="$PULL_REPO:mainnet-3.22.0" pt mirror mainnet 3.22.0 "$TN_IMAGE" >/dev/null 2>&1 && rc=0 || rc=$?
check "a mirror that fails unlocks the project, and fails" bash -c "[[ $rc == 1 && ! -e '$S/lock' ]]"
for sig in INT:130 TERM:143 HUP:129; do
  : >"$S/events"
  MOCK_COPY_STOP=${sig%:*} pt mirror mainnet 3.22.0 "$TN_IMAGE" >/dev/null 2>&1 && rc=0 || rc=$?
  check "a mirror stopped by SIG${sig%:*} unlocks the project, and exits ${sig#*:}" bash -c "[[ $rc == ${sig#*:} && ! -e '$S/lock' ]] && grep -qx unlocked '$S/events'"
done
: >"$S/events"
MOCK_LOCK_TAKEN=$OTHER_RUN pt mirror mainnet 3.22.0 "$TN_IMAGE" >/dev/null 2>&1
check "a run whose lock was removed and taken by another run leaves that run's lock" bash -c "[[ \$(cat '$S/lock') == '$OTHER_RUN' ]] && ! grep -qx unlocked '$S/events'"
rm "$S/lock"
MOCK_UNLOCK_FAIL=1 pt mirror mainnet 3.22.0 "$TN_IMAGE" >"$S/mirror.out" 2>&1 && rc=0 || rc=$?
check "a lock the run cannot remove: it says how, and keeps its status" bash -c "[[ $rc == 0 && -e '$S/lock' ]] &&
  grep -qF 'cannot remove the lock of thorchain/thornode-release-pull: ./scripts/pull-tokens.sh unlock mainnet' '$S/mirror.out'"
rm "$S/lock"
: >"$S/tokens.jsonl"
pt mirror mainnet 3.22.0 "$TN_IMAGE" "$BF_IMAGE" >/dev/null 2>&1
printf '%s\n' "$LIVE_TOKENS" >"$S/tokens.jsonl"

# --- cleanup -------------------------------------------------------------------------------------

cp "$ROOT/repo/thornode-stack/mainnet.yaml" "$S/mainnet.yaml"
echo "      image: $PULL_REPO:mainnet-3.22.0@sha256:$AAAA" >>"$ROOT/repo/thornode-stack/mainnet.yaml"
check "cleanup refuses before the version map is flipped" fails_with 'merge the public flip first' pt cleanup mainnet 3.22.0
cp "$S/mainnet.yaml" "$ROOT/repo/thornode-stack/mainnet.yaml"
echo "      image: $PULL_REPO@sha256:$AAAA" >>"$ROOT/repo/thornode-stack/mainnet.yaml"
check "cleanup refuses a version map that names the private image by digest alone" fails_with 'merge the public flip first' pt cleanup mainnet 3.22.0
cp "$S/mainnet.yaml" "$ROOT/repo/thornode-stack/mainnet.yaml"
MOCK_TAGS_FAIL=1 check "cleanup stops when the tags cannot be listed, keeping the sealed files" bash -c "! (cd '$ROOT/repo' && MOCK_TAGS_FAIL=1 ./scripts/pull-tokens.sh cleanup mainnet 3.22.0 >/dev/null 2>&1) && [[ -d $DIR ]]"
pt cleanup mainnet 3.22.0 2>/dev/null
check "cleanup revokes the release's tokens" test "$(live_count)" = 0
check "cleanup deletes the release's tags" fails grep -q mainnet-3.22.0 "$S/tags"
check "cleanup removes the release's sealed files" test ! -e "$DIR"
check "revoke --all succeeds with nothing left to revoke or remove" pt revoke mainnet --all
mkdir -p "$DIR" && touch "$DIR/x.enc"
pt revoke mainnet 3.22.0 2>/dev/null
check "a bulk revoke removes the release's sealed files" test ! -e "$DIR"
check "stagenet uses its own pull project" bash -c "(cd '$ROOT/repo' && ./scripts/pull-tokens.sh list stagenet) >/dev/null && grep -q 'thornode-release-pull-stagenet' '$S/glab.log'"
command cp -f "$S/tags" "$S/tags.keep"
echo stagenet-3.22.0 >"$S/tags"
check "issue on stagenet without THORNODE_API stops there, saying so" bash -c "(cd '$ROOT/repo' && env -u THORNODE_API -u THORNODE_API_CHECK ./scripts/pull-tokens.sh issue stagenet 3.22.0 $EXPIRES >'$S/noapi.out' 2>&1 || true) &&
  grep -q 'set THORNODE_API for stagenet' '$S/noapi.out' && ! grep -qE 'THORNODE_API_CHECK|chain id|node data comes from' '$S/noapi.out'"
command cp -f "$S/tags.keep" "$S/tags"

# --- setup_pull_secret --------------------------------------------------------------------

DIGEST_IMAGE="registry.gitlab.com/thorchain/devops/node-launcher:pullkey-1.0.1@sha256:$(printf 'c%.0s' {1..64})"
HDIR="$ROOT/hookrepo/pull-tokens/mainnet/3.22.0"

# hook <type> <mnemonic or ""> [image] -> prints EXTRA_ARGS; runs under set -e like update.sh.
# HOOK_CONFIRM='' runs it interactively (no TC_NO_CONFIRM).
hook() {
  (
    cd "$ROOT/hookrepo"
    export TERM=xterm MOCK_MNEMONIC=$2
    if [[ -n ${HOOK_CONFIRM-1} ]]; then export TC_NO_CONFIRM=1; else unset TC_NO_CONFIRM; fi
    set -e
    # shellcheck disable=SC1091
    source ./scripts/core.sh >/dev/null 2>&1
    PULLKEY_IMAGE=${3:-$DIGEST_IMAGE}
    [[ -z ${HOOK_CLEANUP-} ]] || trap 'echo "earlier EXIT trap" >>"$S/events"' EXIT
    NET=mainnet TYPE=$1 NAME=thornode EXTRA_ARGS="-f ./thornode-stack/mainnet.yaml -f $PUBLIC_VALUES ${HOOK_EXTRA-}"
    [[ -z ${HOOK_XTRACE-} ]] || set -x
    [[ -z ${HOOK_TRAP-} ]] || trap 'echo caller-handler' INT TERM
    setup_pull_secret >"$S/hook.out" 2>&1
    set +x
    [[ -z ${HOOK_TRAP-} ]] || trap -p INT TERM >"$S/traps-after"
    # The checks below render the deploy's values files after this subshell.
    [[ -n ${HOOK_CLEANUP-} ]] || trap - EXIT
    [[ -z ${HOOK_UPGRADE-} ]] || pull_secret_drop
    echo "$EXTRA_ARGS"
  )
}
seal_payload() { # seal_payload <pubkey> <token> [expires] [release] [registry]
  printf '{"v":1,"registry":"%s","username":"gitlab+deploy-token-9","token":"%s","release":"%s","expires":"%s"}' \
    "${5:-$PULL_REPO}" "$2" "${4:-3.22.0}" "${3:-$EXPIRES}" | pullkey seal --pubkey "$1"
}

# Renders below need the dependencies: a failed build is reported here, not as a far-off stop.
(cd "$REPO/thornode-stack" && helm dependency build --skip-refresh >/dev/null 2>"$S/dep-build.err") ||
  {
    echo "helm dependency build failed in thornode-stack:" >&2
    cat "$S/dep-build.err" >&2
  }
PRIVATE_VALUES="$ROOT/private.yaml"
{
  echo "thornode:"
  echo "  versions:"
  public_versions
  echo "    - height: 99999999"
  echo "      image: $PULL_REPO:mainnet-3.22.0@sha256:$AAAA"
} >"$PRIVATE_VALUES"
BIFROST_PRIVATE_VALUES="$ROOT/bifrost-private.yaml"
{
  echo "thornode:"
  echo "  versions:"
  public_versions
  echo "    - height: 99999999"
  echo "      image: registry.gitlab.com/thorchain/thornode:mainnet-3.21.5@sha256:$(printf 'd%.0s' {1..64})"
  echo "      containers:"
  echo "        bifrost: $PULL_REPO:mainnet-3.22.0-bifrost@sha256:$(printf 'b%.0s' {1..64})"
} >"$BIFROST_PRIVATE_VALUES"
LAST_PUBLIC=$PUB1
FALLBACK="--set thornode.signer.keyringInitImage=$LAST_PUBLIC"

reset_state
mkdir -p "$HDIR"
seal_payload "$DOG_PUB" SECRETMARK-dog-token >"$HDIR/$DOG_ADDR.enc"
seal_payload "$TORNADO_PUB" OTHER-node-token >"$HDIR/$TORNADO_ADDR.enc"

args=$(hook validator "$DOG_MNEMONIC")
check "hook applies this node's Secret" bash -c "jq_true '.type == \"kubernetes.io/dockerconfigjson\" and .metadata.name == \"thornode-private-pull\"' '$S/applied.json' &&
  jq -r '.data[\".dockerconfigjson\"]' '$S/applied.json' | base64 -d | jq_true '.auths[\"$PULL_REPO\"].password == \"SECRETMARK-dog-token\"'"
check "hook sets the release pull Secret, not an index of either pod's list" bash -c "[[ '$args' == *'--set-string thornode.releasePullSecret=thornode-private-pull'* && '$args' != *imagePullSecrets* ]]"
check "hook pod only waits: no attach, no service account token, non-root, read-only, no privileges" bash -c "jq_true '.spec.containers[0].command == [\"/pullkey\"] and .spec.containers[0].args == [\"wait\"] and (.spec.containers[0].stdin | not) and
  .spec.nodeSelector[\"kubernetes.io/arch\"] == \"amd64\" and
  .metadata.labels[\"app.kubernetes.io/name\"] == \"pullkey\" and
  .spec.automountServiceAccountToken == false and .spec.securityContext.runAsNonRoot and .spec.activeDeadlineSeconds > 0 and
  .spec.containers[0].securityContext.readOnlyRootFilesystem and (.spec.containers[0].securityContext.allowPrivilegeEscalation | not) and
  .spec.containers[0].securityContext.capabilities.drop == [\"ALL\"]' '$S/overrides.json'"
check "hook denies the pullkey pod all network" bash -c "jq_true '.kind == \"NetworkPolicy\" and .spec.podSelector.matchLabels[\"app.kubernetes.io/name\"] == \"pullkey\" and
  .spec.policyTypes == [\"Ingress\", \"Egress\"] and (.spec | has(\"egress\") | not)' '$S/networkpolicy.json'"
check "hook sweeps pullkey pods left by an interrupted run" has "$S/events" "kubectl delete pod -l app.kubernetes.io/name=pullkey"
check "pullkey runs through kubectl exec for this release" has "$S/exec-args" "open --all --name thornode-private-pull --release 3.22.0"
check "the hook pod is deleted" grep -q 'kubectl delete pod pullkey-' "$S/events"
check "the mnemonic is never an argument or in the output" bash -c "! grep -rq 'dog fossil' '$S/kubectl.log' '$S/hook.out' '$S/overrides.json' '$S/exec-args'"
check "the hook prints no token" bash -c "! grep -q SECRETMARK '$S/hook.out' && [[ '$args' != *SECRETMARK* ]]"
DENY_ALL=$(cat "$S/networkpolicy.json")
: >"$S/kubectl.log"
args=$(MOCK_NETPOL_FAILS=1 hook validator "$DOG_MNEMONIC")
check "the NetworkPolicy of an earlier run, unchanged: not applied again, nothing said" bash -c "[[ '$args' == *releasePullSecret* ]] &&
  grep -qx -- '-n thornode get networkpolicy pullkey-deny-all -o json --ignore-not-found' '$S/kubectl.log' && ! grep -qE '(apply|replace) -f' '$S/kubectl.log' && ! grep -qi 'networkpolic' '$S/hook.out'"
for netpol in changed missing; do
  verb=apply
  if [[ $netpol == changed ]]; then
    verb=replace
    # As kubectl edit leaves it: rules that allow all traffic.
    jq '.spec.egress = [{}] | .spec.ingress = [{}]' <<<"$DENY_ALL" >"$S/networkpolicy.json"
  else
    mv "$S/networkpolicy.json" "$S/networkpolicy.gone"
  fi
  args=$(MOCK_NETPOL_FAILS=1 hook validator "$DOG_MNEMONIC")
  check "the NetworkPolicy $netpol and cannot be applied: kubectl's error, and a warning" bash -c "[[ '$args' == *releasePullSecret* ]] &&
    grep -q 'networkpolicies.networking.k8s.io \"pullkey-deny-all\" is forbidden' '$S/hook.out' && grep -q 'the pullkey pod may have network access' '$S/hook.out'"
  : >"$S/kubectl.log"
  args=$(hook validator "$DOG_MNEMONIC")
  check "the NetworkPolicy $netpol: applied again ($verb)" bash -c "[[ '$args' == *releasePullSecret* ]] && jq_true --argjson want '$DENY_ALL' '. == \$want' '$S/networkpolicy.json' &&
    grep -qx -- '-n thornode $verb -f -' '$S/kubectl.log' && ! grep -qi 'networkpolic' '$S/hook.out'"
done
jq '.spec.egress = [{}]' <<<"$DENY_ALL" >"$S/networkpolicy.json"
: >"$S/kubectl.log"
args=$(MOCK_NETPOL_GET_FAILS=1 hook validator "$DOG_MNEMONIC")
check "the NetworkPolicy cannot be read: kubectl's error, a warning, and nothing applied" bash -c "[[ '$args' == *releasePullSecret* ]] &&
  grep -q 'has prevented the request from succeeding' '$S/hook.out' && grep -q 'the pullkey pod may have network access' '$S/hook.out' &&
  ! grep -qE '(apply|replace) -f' '$S/kubectl.log'"
printf '%s\n' "$DENY_ALL" >"$S/networkpolicy.json"
args=$(HOOK_XTRACE=1 hook validator "$DOG_MNEMONIC")
PAYLOAD=$(jq -r '.data[".dockerconfigjson"]' "$S/applied.json")
check "bash -x does not trace the token, plain or encoded" bash -c "[[ '$args' == *releasePullSecret* ]] && ! grep -q SECRETMARK '$S/hook.out' && ! grep -qF '$PAYLOAD' '$S/hook.out'"
: >"$S/kubectl.log"
args=$(HOOK_CONFIRM='' hook validator "$DOG_MNEMONIC" </dev/null)
check "declining the prompt opens nothing, and does not get the mnemonic Secret" bash -c "! grep -q 'exec' '$S/kubectl.log' && ! grep -q 'thornode-mnemonic' '$S/kubectl.log' && [[ '$args' != *releasePullSecret* ]]"
: >"$S/kubectl.log"
args=$(HOOK_CONFIRM='' MOCK_PULL_SECRET_RELEASE=3.22.0 HOOK_EXTRA="-f $PRIVATE_VALUES" hook validator "$DOG_MNEMONIC" </dev/null)
check "declining the prompt keeps the Secret this release already has" bash -c "! grep -q 'exec' '$S/kubectl.log' && grep -q 'Keeping the thornode-private-pull Secret' '$S/hook.out' && [[ '$args' == *releasePullSecret* ]]"
args=$(HOOK_CONFIRM='' HOOK_EXTRA="-f $PRIVATE_VALUES" hook validator "$DOG_MNEMONIC" </dev/null)
check "declining the prompt without a Secret: the banner, and no second question" bash -c "grep -q 'will NOT run' '$S/hook.out' && ! grep -q 'Are you sure' '$S/hook.out' && [[ '$args' != *releasePullSecret* ]]"
rm -f "$S/applied.json"
mnemonic=${DOG_MNEMONIC/ /$'\r\n'}
args=$(hook validator "${mnemonic/ /$'\n'}")
check "a mnemonic stored over several lines (CRLF or LF) opens its token" bash -c "[[ '$args' == *releasePullSecret* ]] && jq -r '.data[\".dockerconfigjson\"]' '$S/applied.json' | base64 -d | jq_true '.auths[\"$PULL_REPO\"].password == \"SECRETMARK-dog-token\"'"

args=$(HOOK_TRAP=1 hook validator "$DOG_MNEMONIC")
check "setup_pull_secret gives the caller's INT and TERM handlers back" bash -c "[[ '$args' == *releasePullSecret* && \$(grep -c caller-handler '$S/traps-after') == 2 ]]"
rm -f "$S/applied.json"
args=$(hook validator "$BADGE_MNEMONIC")
check "no token for this node: public path" bash -c "[[ ! -e '$S/applied.json' && '$args' != *releasePullSecret* ]] && grep -q 'No live pull token for this node' '$S/hook.out' && grep -q '$BADGE_PUB' '$S/hook.out'"
args=$(HOOK_EXTRA="-f $PRIVATE_VALUES" hook validator "$BADGE_MNEMONIC")
check "no token, private last version: keyring-init falls back to the newest public image" bash -c "[[ '$args' == *'$FALLBACK'* ]]"
render_keyring() { # render_keyring <EXTRA_ARGS>: the keyring init images and pull Secrets of both pods
  # shellcheck disable=SC2086 # $1 is the hook's EXTRA_ARGS, split as core.sh splits them
  (cd "$ROOT/hookrepo" && helm template ./thornode-stack $1 --set global.passwordSecret=thornode-password \
    --set global.mnemonicSecret=thornode-mnemonic --set global.net=mainnet --set thornode.type=validator \
    --show-only charts/thornode/templates/cosmosfullnode.yaml) |
    awk '/^  podTemplate:$/ { pod = "thornode" } /^  additionalVersionedPods:$/ { pod = "bifrost" }
      /imagePullSecrets/ { n++ }
      /^ *imagePullSecrets:$/ { s = 1; next }
      s && /^ *- name: / { secret[pod] = secret[pod] (secret[pod] == "" ? "" : ",") $NF; next }
      { s = 0 }
      /- name: (keyring-init|init-keyring)$/ { k = $NF; next }
      k != "" && /image: / { img[k] = $NF; k = "" }
      END { print img["keyring-init"] "|" img["init-keyring"] "|" secret["thornode"] "|" secret["bifrost"] "|" n + 0 }'
}
rendered=$(render_keyring "$args")
check "no token, private last version, rendered: both keyring init containers use the public image, no pull Secret" test "$rendered" = "$LAST_PUBLIC|$LAST_PUBLIC|||0"
check "no token, private last version: the banner says the node will not run the release" grep -q 'will NOT run 3.22.0 at its upgrade height' "$S/hook.out"
# The deploy sets global.mnemonicSecret, which the XMR signer's checks need: the version map is
# read without them.
SIGNER="--set thornode.bifrost.xmrSigner.enabled=true"
args=$(HOOK_EXTRA="-f $PRIVATE_VALUES $SIGNER" hook validator "$BADGE_MNEMONIC") || args=stopped
check "no token, XMR signer on, private last version: the version map is read, keyring-init falls back" bash -c "[[ '$args' == *'$FALLBACK'* && '$args' != *xmrSigner.enabled=false* ]] && ! grep -q 'Could not render' '$S/hook.out'"
args=$(HOOK_EXTRA="$SIGNER" hook validator "$BADGE_MNEMONIC") || args=stopped
check "... and after the public flip, its files still in the repository: the update goes on" bash -c "[[ '$args' != stopped && '$args' != *keyringInitImage* && '$args' != *xmrSigner.enabled=false* ]] && ! grep -q 'Could not render' '$S/hook.out'"
args=$(HOOK_EXTRA="-f $BIFROST_PRIVATE_VALUES" hook validator "$BADGE_MNEMONIC")
check "no token, only bifrost private: still the banner" grep -q 'will NOT run' "$S/hook.out"
args=$(HOOK_EXTRA="-f $PRIVATE_VALUES" hook validator "$DOG_MNEMONIC")
check "with a token, keyring-init keeps the private image" bash -c "[[ '$args' != *keyringInitImage* && '$args' == *releasePullSecret* ]]"
rendered=$(render_keyring "$args")
PRIVATE_IMAGE="$PULL_REPO:mainnet-3.22.0@sha256:$AAAA"
check "with a token, rendered: both keyring init containers use the private image, and both pods the pull Secret" test "$rendered" = "$PRIVATE_IMAGE|$PRIVATE_IMAGE|thornode-private-pull|thornode-private-pull|2"
OWN_SECRETS="$ROOT/own-pull-secrets.yaml"
printf 'thornode:\n  imagePullSecrets:\n    - name: mirror-pull\n  bifrost:\n    imagePullSecrets:\n      - name: signer-pull\n      - name: thornode-private-pull\n' >"$OWN_SECRETS"
args=$(HOOK_EXTRA="-f $PRIVATE_VALUES -f $OWN_SECRETS" hook validator "$DOG_MNEMONIC")
rendered=$(render_keyring "$args")
check "with a token, rendered: pull Secrets from the values are kept, the release's added once" test "$rendered" = "$PRIVATE_IMAGE|$PRIVATE_IMAGE|mirror-pull,thornode-private-pull|signer-pull,thornode-private-pull|2"
args=$(HOOK_EXTRA="-f $PRIVATE_VALUES -f $OWN_SECRETS" hook validator "$BADGE_MNEMONIC")
rendered=$(render_keyring "$args")
check "no token, rendered: pull Secrets from the values, unchanged" test "$rendered" = "$LAST_PUBLIC|$LAST_PUBLIC|mirror-pull|signer-pull,thornode-private-pull|2"

seal_payload "$DOG_PUB" SECRETMARK-expired-token "$(date -u +%F)" >"$HDIR/$DOG_ADDR.enc"
rm -f "$S/applied.json"
args=$(HOOK_EXTRA="-f $PRIVATE_VALUES" hook validator "$DOG_MNEMONIC")
check "an expired token is not applied, and keyring-init falls back" bash -c "[[ ! -e '$S/applied.json' && '$args' == *'$FALLBACK'* ]] && grep -q 'expired or for another release' '$S/hook.out'"
seal_payload "$DOG_PUB" SECRETMARK-dog-token "$EXPIRES" 3.21.9 >"$HDIR/$DOG_ADDR.enc"
args=$(hook validator "$DOG_MNEMONIC")
check "a token for another release is not applied" bash -c "[[ ! -e '$S/applied.json' && '$args' != *releasePullSecret* ]]"
{
  seal_payload "$DOG_PUB" SECRETMARK-DEAD-token
  seal_payload "$DOG_PUB" SECRETMARK-live-token
} >"$HDIR/$DOG_ADDR.enc"
rm -f "$S/applied.json"
args=$(hook validator "$DOG_MNEMONIC")
check "a token GitLab refuses is skipped for the next live one" bash -c "jq -r '.data[\".dockerconfigjson\"]' '$S/applied.json' | base64 -d | grep -q SECRETMARK-live-token"
seal_payload "$DOG_PUB" SECRETMARK-DEAD-token >"$HDIR/$DOG_ADDR.enc"
rm -f "$S/applied.json"
args=$(HOOK_EXTRA="-f $PRIVATE_VALUES" hook validator "$DOG_MNEMONIC")
check "only a token GitLab refuses: not applied, the public path" bash -c "[[ ! -e '$S/applied.json' && '$args' != *releasePullSecret* && '$args' == *'$FALLBACK'* ]] && grep -q 'GitLab refused' '$S/hook.out'"
{
  seal_payload "$DOG_PUB" SECRETMARK-EMPTY-token
  seal_payload "$DOG_PUB" SECRETMARK-live-token
} >"$HDIR/$DOG_ADDR.enc"
rm -f "$S/applied.json"
args=$(hook validator "$DOG_MNEMONIC")
check "a token GitLab grants no pull access (another project's) is skipped for the next live one" bash -c "jq -r '.data[\".dockerconfigjson\"]' '$S/applied.json' | base64 -d | grep -q SECRETMARK-live-token"
seal_payload "$DOG_PUB" SECRETMARK-EMPTY-token >"$HDIR/$DOG_ADDR.enc"
rm -f "$S/applied.json"
args=$(HOOK_EXTRA="-f $PRIVATE_VALUES" hook validator "$DOG_MNEMONIC")
check "only a token without pull access: not applied, the public path" bash -c "[[ ! -e '$S/applied.json' && '$args' != *releasePullSecret* && '$args' == *'$FALLBACK'* ]] && grep -q 'GitLab refused' '$S/hook.out'"
{
  seal_payload "$DOG_PUB" SECRETMARK-DEAD-token
  seal_payload "$DOG_PUB" SECRETMARK-FLAKY-token
} >"$HDIR/$DOG_ADDR.enc"
rm -f "$S/applied.json"
if HOOK_EXTRA="-f $PRIVATE_VALUES" hook validator "$DOG_MNEMONIC" >/dev/null 2>&1; then stopped=no; else stopped=yes; fi
check "one token refused and another unchecked: none used, stops when non-interactive" bash -c "[[ $stopped == yes && ! -e '$S/applied.json' ]] && grep -q 'could not check another' '$S/hook.out'"
seal_payload "$DOG_PUB" SECRETMARK-FLAKY-token >"$HDIR/$DOG_ADDR.enc"
args=$(hook validator "$DOG_MNEMONIC")
check "GitLab does not answer for the only token: used unchecked" bash -c "[[ '$args' == *releasePullSecret* ]] && grep -q 'using it unchecked' '$S/hook.out'"
seal_payload "$DOG_PUB" SECRETMARK-FORBIDDEN-token >"$HDIR/$DOG_ADDR.enc"
args=$(HOOK_EXTRA="-f $PRIVATE_VALUES" hook validator "$DOG_MNEMONIC")
check "a 403 (an IP block, a proxy) does not make a token dead: used unchecked" bash -c "[[ '$args' == *releasePullSecret* ]] && grep -q 'using it unchecked' '$S/hook.out' && ! grep -q 'GitLab refused' '$S/hook.out'"
{
  seal_payload "$DOG_PUB" SECRETMARK-DEAD-token
  seal_payload "$DOG_PUB" SECRETMARK-FORBIDDEN-token
} >"$HDIR/$DOG_ADDR.enc"
rm -f "$S/applied.json"
if HOOK_EXTRA="-f $PRIVATE_VALUES" hook validator "$DOG_MNEMONIC" >/dev/null 2>&1; then stopped=no; else stopped=yes; fi
check "one token refused and another answered 403: none used, stops when non-interactive" bash -c "[[ $stopped == yes && ! -e '$S/applied.json' ]] && grep -q 'could not check another' '$S/hook.out'"
token_live() { # token_live <username> [<registry> <net>]: pull_token_live's status for that Secret
  local config
  config=$(jq -cn --arg u "$1" --arg r "${2:-registry.gitlab.com/thorchain/thornode-release-pull}" \
    '{auths: {($r): {username: $u, password: "SECRETMARK-live-token"}}}' | base64 | tr -d '\n')
  (
    cd "$ROOT/hookrepo"
    export TERM=xterm NET=${3:-mainnet}
    # shellcheck disable=SC1091
    source ./scripts/core.sh >/dev/null 2>&1
    pull_token_live "$(jq -cn --arg c "$config" '{apiVersion: "v1", data: {".dockerconfigjson": $c}}')"
  )
}
: >"$S/curl-K.log"
status=0
token_live $'gitlab+deploy-token-9"\nupload-file = "/etc/hostname' || status=$?
check "a username that would add lines to curl's config is refused before curl runs" bash -c "[[ $status == 1 && ! -s '$S/curl-K.log' ]]"
status=0
token_live gitlab+deploy-token-9 || status=$?
check "the token check grants a token with pull access" test "$status" = 0
status=0
token_live gitlab+deploy-token-DENIED || status=$?
check "GitLab's own 403 (DENIED) denies the token" test "$status" = 4
seal_payload "$DOG_PUB" SECRETMARK-DENIED-token >"$HDIR/$DOG_ADDR.enc"
rm -f "$S/applied.json"
args=$(PULL_TOKEN_OPTIONAL=1 HOOK_EXTRA="-f $PRIVATE_VALUES" hook validator "$DOG_MNEMONIC")
check "a sole token GitLab denies is not applied, PULL_TOKEN_OPTIONAL=1: the public path" bash -c "[[ ! -e '$S/applied.json' && '$args' != *releasePullSecret* && '$args' == *'$FALLBACK'* ]] && grep -q 'GitLab denied' '$S/hook.out'"
rm -f "$S/applied.json"
if HOOK_EXTRA="-f $PRIVATE_VALUES" hook validator "$DOG_MNEMONIC" >/dev/null 2>&1; then stopped=no; else stopped=yes; fi
check "a sole token GitLab denies, private version map: none used, stops when non-interactive" bash -c "[[ $stopped == yes && ! -e '$S/applied.json' ]] && grep -q 'Could not use this node.s pull token' '$S/hook.out'"
args=$(MOCK_PULL_SECRET_RELEASE=3.22.0 HOOK_EXTRA="-f $PRIVATE_VALUES" hook validator "$DOG_MNEMONIC")
check "a sole token GitLab denies: the Secret this release already has is kept" bash -c "[[ ! -e '$S/applied.json' && '$args' == *releasePullSecret* ]] && grep -q 'Keeping the thornode-private-pull Secret' '$S/hook.out'"
{
  seal_payload "$DOG_PUB" SECRETMARK-DENIED-token
  seal_payload "$DOG_PUB" SECRETMARK-FLAKY-token
} >"$HDIR/$DOG_ADDR.enc"
if HOOK_EXTRA="-f $PRIVATE_VALUES" hook validator "$DOG_MNEMONIC" >/dev/null 2>&1; then stopped=no; else stopped=yes; fi
check "one token GitLab denies and another unchecked: none used, stops when non-interactive" bash -c "[[ $stopped == yes && ! -e '$S/applied.json' ]] && grep -q 'could not check another' '$S/hook.out'"
: >"$S/curl-K.log"
status=0
token_live gitlab+deploy-token-9 registry.gitlab.com/thorchain/thornode-release-pull-stagenet mainnet || status=$?
check "a mainnet node skips a stagenet token without asking GitLab" bash -c "[[ $status == 3 && ! -s '$S/curl-K.log' ]]"
status=0
token_live gitlab+deploy-token-9 registry.gitlab.com/thorchain/thornode-release-pull-stagenet stagenet || status=$?
check "a stagenet node grants a stagenet token" test "$status" = 0
status=0
: >"$S/curl-K.log"
token_live gitlab+deploy-token-9 registry.gitlab.com/thorchain/thornode-release-pull stagenet || status=$?
check "a stagenet node skips a mainnet token without asking GitLab" bash -c "[[ $status == 3 && ! -s '$S/curl-K.log' ]]"
for net in mainnet stagenet chainnet; do
  issued=$(sed -n "s/^ *$net) prefix=[a-z]* PULL_PROJECT=\([^ ]*\) ;;$/\1/p" "$REPO/scripts/pull-tokens.sh")
  checked=$(
    cd "$ROOT/hookrepo"
    export TERM=xterm NET=$net
    # shellcheck disable=SC1091
    source ./scripts/core.sh >/dev/null 2>&1
    pull_project
  )
  check "$net: the hook checks tokens for the project pull-tokens.sh issues them for" bash -c "[[ -n '$issued' && '$issued' == '$checked' ]]"
done
{
  seal_payload "$DOG_PUB" SECRETMARK-stagenet-token "" "" "$PULL_REPO-stagenet"
  seal_payload "$DOG_PUB" SECRETMARK-dog-token
} >"$HDIR/$DOG_ADDR.enc"
rm -f "$S/applied.json"
args=$(hook validator "$DOG_MNEMONIC")
check "another net's token first: skipped, this net's token applied" bash -c "[[ '$args' == *releasePullSecret* ]] &&
  jq -r '.data[\".dockerconfigjson\"]' '$S/applied.json' | base64 -d | jq_true '.auths | keys == [\"$PULL_REPO\"] and .[\"$PULL_REPO\"].password == \"SECRETMARK-dog-token\"'"
seal_payload "$DOG_PUB" SECRETMARK-stagenet-token "" "" "$PULL_REPO-stagenet" >"$HDIR/$DOG_ADDR.enc"
rm -f "$S/applied.json"
args=$(hook validator "$DOG_MNEMONIC")
check "only another net's token: not applied, said, public path" bash -c "[[ ! -e '$S/applied.json' && '$args' != *releasePullSecret* ]] && grep -q 'No pull token sealed to this node is for thorchain/thornode-release-pull:' '$S/hook.out'"
{
  seal_payload "$DOG_PUB" SECRETMARK-stagenet-token "" "" "$PULL_REPO-stagenet"
  seal_payload "$DOG_PUB" SECRETMARK-FLAKY-token
} >"$HDIR/$DOG_ADDR.enc"
rm -f "$S/applied.json"
args=$(hook validator "$DOG_MNEMONIC")
check "another net's token and one GitLab cannot check: the skipped one does not stop it" bash -c "[[ '$args' == *releasePullSecret* ]] && grep -q 'using it unchecked' '$S/hook.out' &&
  jq -r '.data[\".dockerconfigjson\"]' '$S/applied.json' | base64 -d | jq_true '.auths | keys == [\"$PULL_REPO\"] and .[\"$PULL_REPO\"].password == \"SECRETMARK-FLAKY-token\"'"
seal_payload "$DOG_PUB" SECRETMARK-dog-token >"$HDIR/$DOG_ADDR.enc"
args=$(MOCK_GITLAB_DOWN=1 hook validator "$DOG_MNEMONIC")
check "GitLab cannot be reached: the token is used unchecked" bash -c "[[ '$args' == *releasePullSecret* ]] && grep -q 'using it unchecked' '$S/hook.out'"
args=$(MOCK_NO_AMD64=1 PULL_TOKEN_OPTIONAL=1 HOOK_EXTRA="-f $PRIVATE_VALUES" hook validator "$DOG_MNEMONIC")
check "a cluster without amd64 nodes: said plainly, then the public path" bash -c "grep -q 'no amd64 node' '$S/hook.out' && [[ '$args' != *releasePullSecret* && '$args' == *'$FALLBACK'* ]]"
if MOCK_NO_AMD64=1 HOOK_EXTRA="-f $PRIVATE_VALUES" hook validator "$DOG_MNEMONIC" >/dev/null 2>&1; then stopped=no; else stopped=yes; fi
check "a cluster without amd64 nodes: stops when non-interactive" stopped_saying 'has no amd64 node' "$(cat "$S/hook.out")"

: >"$S/kubectl.log"
args=$(HOOK_EXTRA="-f $PRIVATE_VALUES" hook validator "$DOG_MNEMONIC" "registry.gitlab.com/thorchain/devops/node-launcher:pullkey-1.0.1")
check "an unpinned helper image is never run" bash -c "! grep -q ' run ' '$S/kubectl.log' && grep -q 'no pinned pullkey image' '$S/hook.out' && [[ '$args' == *'$FALLBACK'* ]]"
args=$(hook validator "")
check "no mnemonic secret: warns, public path" bash -c "grep -q 'No thornode-mnemonic secret' '$S/hook.out' && [[ '$args' != *releasePullSecret* ]]"
: >"$S/events"
args=$(MOCK_POD_FAILS=1 hook validator "$DOG_MNEMONIC")
check "the pod does not start (public version map): deleted, public path" bash -c "grep -q 'Could not start the pullkey pod' '$S/hook.out' && [[ '$args' != *releasePullSecret* ]] && grep -q 'kubectl delete pod pullkey-' '$S/events'"
if MOCK_POD_FAILS=1 HOOK_EXTRA="-f $PRIVATE_VALUES" hook validator "$DOG_MNEMONIC" >/dev/null 2>&1; then stopped=no; else stopped=yes; fi
check "the pod does not start, private last version: stops when non-interactive" stopped_saying 'Could not start the pullkey pod' "$(cat "$S/hook.out")"
args=$(MOCK_POD_FAILS=1 PULL_TOKEN_OPTIONAL=1 HOOK_EXTRA="-f $PRIVATE_VALUES" hook validator "$DOG_MNEMONIC")
check "the pod does not start, PULL_TOKEN_OPTIONAL=1: banner, then the public path" bash -c "grep -q 'will NOT run' '$S/hook.out' && [[ '$args' == *'$FALLBACK'* ]]"
args=$(MOCK_POD_FAILS=1 MOCK_PULL_SECRET_RELEASE=3.22.0 HOOK_EXTRA="-f $PRIVATE_VALUES" hook validator "$DOG_MNEMONIC")
check "the pod does not start: keeps the Secret from the last update" bash -c "grep -q 'Keeping the thornode-private-pull Secret' '$S/hook.out' && [[ '$args' == *releasePullSecret* && '$args' != *keyringInitImage* ]]"
for failure in EXEC APPLY; do
  case $failure in
    EXEC) said='Could not open this node' ;;
    APPLY) said='Could not apply the thornode-private-pull Secret' ;;
    *) said="an unknown failure kind: $failure" ;;
  esac
  : >"$S/events"
  export "MOCK_${failure}_FAILS=1"
  args=$(MOCK_PULL_SECRET_RELEASE=3.22.0 HOOK_EXTRA="-f $PRIVATE_VALUES" hook validator "$DOG_MNEMONIC")
  check "$failure fails: said, the pod goes, and the Secret of this release is kept" bash -c "grep -q '$said' '$S/hook.out' && grep -q 'Keeping the thornode-private-pull Secret' '$S/hook.out' &&
    [[ '$args' == *releasePullSecret* ]] && grep -q 'kubectl delete pod pullkey-' '$S/events'"
  if HOOK_EXTRA="-f $PRIVATE_VALUES" hook validator "$DOG_MNEMONIC" >/dev/null 2>&1; then stopped=no; else stopped=yes; fi
  check "$failure fails without a Secret, private version map: stops when non-interactive, saying why" bash -c "[[ $stopped == yes ]] && grep -q '$said' '$S/hook.out' && grep -q 'Could not use this node.s pull token' '$S/hook.out'"
  args=$(PULL_TOKEN_OPTIONAL=1 HOOK_EXTRA="-f $PRIVATE_VALUES" hook validator "$DOG_MNEMONIC")
  check "$failure fails, PULL_TOKEN_OPTIONAL=1: the banner, then the public path" bash -c "grep -q 'will NOT run' '$S/hook.out' && [[ '$args' != *releasePullSecret* && '$args' == *'$FALLBACK'* ]]"
  unset "MOCK_${failure}_FAILS"
done
args=$(MOCK_POD_FAILS=1 MOCK_PULL_SECRET_RELEASE=3.21.0 PULL_TOKEN_OPTIONAL=1 HOOK_EXTRA="-f $PRIVATE_VALUES" hook validator "$DOG_MNEMONIC")
check "the pod does not start: a Secret of another release is not kept" bash -c "[[ '$args' != *releasePullSecret* && '$args' == *'$FALLBACK'* ]]"

args=$(MOCK_K8S_DOWN=1 hook validator "$DOG_MNEMONIC")
check "the mnemonic Secret cannot be read (public version map): warns, public path" bash -c "grep -q 'Could not read the thornode-mnemonic secret' '$S/hook.out' && [[ '$args' != *releasePullSecret* ]]"
if MOCK_K8S_DOWN=1 HOOK_EXTRA="-f $PRIVATE_VALUES" hook validator "$DOG_MNEMONIC" >/dev/null 2>&1; then stopped=no; else stopped=yes; fi
check "the mnemonic Secret cannot be read, private last version: stops like any open failure" stopped_saying 'Could not read the thornode-mnemonic secret' "$(cat "$S/hook.out")"
PRIVATE_REF="$PULL_REPO:mainnet-3.22.0@sha256:$AAAA"
DEPLOYED_PUBLIC="99999999 $LAST_PUBLIC bifrost=$LAST_PUBLIC"
if MOCK_CFN_HEIGHT=100000000 MOCK_CFN_VERSIONS="$DEPLOYED_PUBLIC" HOOK_EXTRA="-f $PRIVATE_VALUES" PULL_TOKEN_OPTIONAL=1 hook validator "$BADGE_MNEMONIC" >/dev/null 2>&1; then stopped=no; else stopped=yes; fi
check "no token, private patch of a running height: the update refuses" stopped_saying 'replaces the image this node runs at height 99999999' "$(cat "$S/hook.out")"
UNDER_VALUES="$ROOT/under.yaml"
{
  echo "thornode:"
  echo "  versions:"
  public_versions | sed -n 1,4p
  echo "    - height: 28366100"
  echo "      image: $PULL_REPO:mainnet-3.21.6@sha256:$AAAA"
  echo "    - height: 99999999"
  echo "      image: $LAST_PUBLIC"
} >"$UNDER_VALUES"
DEPLOYED_RUNNING="28366100 $LAST_PUBLIC bifrost=$LAST_PUBLIC"
if MOCK_CFN_VERSIONS="$DEPLOYED_RUNNING" HOOK_EXTRA="-f $UNDER_VALUES" PULL_TOKEN_OPTIONAL=1 hook validator "$BADGE_MNEMONIC" >/dev/null 2>&1; then stopped=no; else stopped=yes; fi
check "no token, private patch under a newer public upgrade entry: the update refuses" stopped_saying 'replaces the image this node runs at height 28366100' "$(cat "$S/hook.out")"
BIFROST_REF="$PULL_REPO:mainnet-3.22.0-bifrost@sha256:$BBBB"
DEPLOYED_SAME="99999999 registry.gitlab.com/thorchain/thornode:mainnet-3.21.5@sha256:$(printf 'd%.0s' {1..64}) bifrost=$BIFROST_REF"
args=$(MOCK_CFN_HEIGHT=100000000 MOCK_CFN_VERSIONS="$DEPLOYED_SAME" HOOK_EXTRA="-f $BIFROST_PRIVATE_VALUES" PULL_TOKEN_OPTIONAL=1 hook validator "$BADGE_MNEMONIC")
check "no token, the same private entry already deployed at a reached height: the update goes on" bash -c "[[ '$args' == *'$PUBLIC_VALUES'* ]] && ! grep -q 'replaces the image' '$S/hook.out'"
args=$(MOCK_CFN_VERSIONS="99999999 registry.gitlab.com/thorchain/thornode:mainnet-3.21.5@sha256:$(printf 'd%.0s' {1..64}) bifrost=$PUB1" HOOK_EXTRA="-f $BIFROST_PRIVATE_VALUES" PULL_TOKEN_OPTIONAL=1 hook validator "$BADGE_MNEMONIC")
check "no token, a private image in an entry still ahead: the update goes on (an upgrade)" bash -c "! grep -q 'replaces the image' '$S/hook.out' && grep -q 'will NOT run' '$S/hook.out'"
BOTH_VALUES="$ROOT/both.yaml"
{
  sed '$d' "$UNDER_VALUES" | sed '$d'
  echo "    - height: 99999999"
  echo "      image: $PULL_REPO:mainnet-3.22.0@sha256:$AAAA"
} >"$BOTH_VALUES"
args=$(MOCK_CFN_VERSIONS="$DEPLOYED_RUNNING" HOOK_EXTRA="-f $BOTH_VALUES" ALLOW_PATCH_GUARD_BYPASS=1 PULL_TOKEN_OPTIONAL=1 hook validator "$BADGE_MNEMONIC")
# shellcheck disable=SC2086 # $args is the hook's EXTRA_ARGS, split as core.sh splits them
RUNNING=$(cd "$ROOT/hookrepo" && helm template ./thornode-stack $args --set global.net=mainnet --show-only charts/thornode/templates/cosmosfullnode.yaml 2>/dev/null |
  awk '/^    versions:$/ { v = 1; next } v && !/^      / { v = 0 } v && /^      [ -] height: 28366100$/ { h = 1; next } h && /^      [ -] image: / { print $NF; h = 0 }')
check "ALLOW_PATCH_GUARD_BYPASS=1 keeps the running image at every patched height" bash -c "[[ '$RUNNING' == '$LAST_PUBLIC' ]] && grep -q 'will NOT run' '$S/hook.out'"
if MOCK_CFN_VERSIONS="$DEPLOYED_RUNNING" HOOK_EXTRA="-f $BOTH_VALUES --set thornode.versions[1].image=$PULL_REPO:mainnet-3.21.6@sha256:$AAAA" ALLOW_PATCH_GUARD_BYPASS=1 PULL_TOKEN_OPTIONAL=1 hook validator "$BADGE_MNEMONIC" >/dev/null 2>&1; then stopped=no; else stopped=yes; fi
check "ALLOW_PATCH_GUARD_BYPASS=1 refuses when a --set overrides the kept version map" stopped_saying 'a --set in EXTRA_ARGS overrides the version map' "$(cat "$S/hook.out")"
mkdir -p "$S/nomap"
if MOCK_CFN_VERSIONS="$DEPLOYED_RUNNING" HOOK_EXTRA="-f $S/nomap/missing.yaml" PULL_TOKEN_OPTIONAL=1 hook validator "$BADGE_MNEMONIC" >/dev/null 2>&1; then stopped=no; else stopped=yes; fi
check "no token, the version map cannot be rendered while a private release is in flight: the update refuses" stopped_saying 'while a private release is in flight: fix the error above' "$(cat "$S/hook.out")"
check "... naming helm's own error" grep -q 'Could not render the version map: Error: .*missing.yaml' "$S/hook.out"
args=$(MOCK_CFN_HEIGHT=100000000 MOCK_CFN_VERSIONS="$DEPLOYED_PUBLIC" HOOK_EXTRA="-f $PRIVATE_VALUES" ALLOW_PATCH_GUARD_BYPASS=1 PULL_TOKEN_OPTIONAL=1 hook validator "$BADGE_MNEMONIC")
# shellcheck disable=SC2086 # $args is the hook's EXTRA_ARGS, split as core.sh splits them
KEPT=$(cd "$ROOT/hookrepo" && helm template ./thornode-stack $args --set global.net=mainnet --show-only charts/thornode/templates/cosmosfullnode.yaml 2>/dev/null |
  awk '/^    versions:$/ { v = 1; next } v && !/^      / { v = 0 } v && /^      [ -] image: / { i = $NF } END { print i }')
check "ALLOW_PATCH_GUARD_BYPASS=1: the update goes on, keeping the image deployed at that height" bash -c "[[ '$KEPT' == '$LAST_PUBLIC' ]] && grep -q 'keeps the images it runs at height 99999999' '$S/hook.out'"
mkdir -p "$ROOT/tmp dir"
args=$(TMPDIR="$ROOT/tmp dir" MOCK_CFN_HEIGHT=100000000 MOCK_CFN_VERSIONS="$DEPLOYED_PUBLIC" HOOK_EXTRA="-f $PRIVATE_VALUES" ALLOW_PATCH_GUARD_BYPASS=1 PULL_TOKEN_OPTIONAL=1 hook validator "$BADGE_MNEMONIC") || args=stopped
check "ALLOW_PATCH_GUARD_BYPASS=1 with a TMPDIR holding a space: the kept version map still reaches helm" bash -c "[[ '$args' == *'-f /tmp/node-launcher-versions.'* ]]"
file=$(MOCK_CFN_HEIGHT=100000000 MOCK_CFN_VERSIONS="$DEPLOYED_PUBLIC" HOOK_EXTRA="-f $PRIVATE_VALUES" ALLOW_PATCH_GUARD_BYPASS=1 PULL_TOKEN_OPTIONAL=1 HOOK_CLEANUP=1 hook validator "$BADGE_MNEMONIC" |
  grep -o '[^ ]*/node-launcher-versions\.[A-Za-z0-9]*' || true)
check "the bypass values file is removed when the run ends, after an EXIT trap already set" bash -c "[[ -n '$file' && ! -e '$file' ]] && grep -q 'earlier EXIT trap' '$S/events'"
if MOCK_CFN_HEIGHT=100000000 MOCK_CFN_VERSIONS="28366100 $LAST_PUBLIC" HOOK_EXTRA="-f $PRIVATE_VALUES" PULL_TOKEN_OPTIONAL=1 hook validator "$BADGE_MNEMONIC" >/dev/null 2>&1; then stopped=no; else stopped=yes; fi
check "no token, a new private entry at a height already reached: the update refuses, saying so" bash -c "[[ $stopped == yes ]] && grep -q 'adds an entry at height 99999999, which this node has already reached' '$S/hook.out'"
if MOCK_CFN_NOHEIGHT=1 MOCK_CFN_VERSIONS="28366100 $LAST_PUBLIC" HOOK_EXTRA="-f $PRIVATE_VALUES" PULL_TOKEN_OPTIONAL=1 hook validator "$BADGE_MNEMONIC" >/dev/null 2>&1; then stopped=no; else stopped=yes; fi
check "no token, a new private entry and no reported height: the update refuses, saying so" bash -c "[[ $stopped == yes ]] && grep -q 'has not reported the height' '$S/hook.out'"
args=$(MOCK_CFN_NOHEIGHT=1 MOCK_CFN_VERSIONS="28366100 $LAST_PUBLIC" HOOK_EXTRA="-f $PRIVATE_VALUES" ALLOW_PATCH_GUARD_BYPASS=1 PULL_TOKEN_OPTIONAL=1 hook validator "$BADGE_MNEMONIC")
# shellcheck disable=SC2086 # $args is the hook's EXTRA_ARGS, split as core.sh splits them
HEIGHTS=$(cd "$ROOT/hookrepo" && helm template ./thornode-stack $args --set global.net=mainnet --show-only charts/thornode/templates/cosmosfullnode.yaml 2>/dev/null |
  awk '/^    versions:$/ { v = 1; next } v && !/^      / { v = 0 } v && /^      [ -] height: / { printf "%s ", $NF }')
check "ALLOW_PATCH_GUARD_BYPASS=1 leaves the new private entry out, and says so" bash -c "[[ '$HEIGHTS' != *99999999* && -n '$HEIGHTS' ]] && grep -q 'new private entry at height 99999999 is left out' '$S/hook.out'"
HL_PUBLIC_VALUES="$ROOT/heightless-public.yaml"
{
  echo "thornode:"
  echo "  versions:"
  public_versions | sed -n 1,4p
  echo "    - image: $PUB1"
  echo "    - height: 99999999"
  echo "      image: $PULL_REPO:mainnet-3.22.0@sha256:$AAAA"
} >"$HL_PUBLIC_VALUES"
args=$(MOCK_CFN_HEIGHT=100000000 MOCK_CFN_VERSIONS="$DEPLOYED_PUBLIC" HOOK_EXTRA="-f $HL_PUBLIC_VALUES" ALLOW_PATCH_GUARD_BYPASS=1 PULL_TOKEN_OPTIONAL=1 hook validator "$BADGE_MNEMONIC" 2>/dev/null) || args=failed
check "ALLOW_PATCH_GUARD_BYPASS=1 keeps a public entry without a height as it is" bash -c "[[ '$args' == *node-launcher-versions* ]] && grep -q 'keeps the images it runs at height 99999999' '$S/hook.out'"
HEIGHTLESS_VALUES="$ROOT/heightless.yaml"
{
  echo "thornode:"
  echo "  versions:"
  public_versions
  echo "    - image: $PULL_REPO:mainnet-3.22.0@sha256:$AAAA"
} >"$HEIGHTLESS_VALUES"
if MOCK_CFN_HEIGHT=100000000 MOCK_CFN_VERSIONS="$DEPLOYED_PUBLIC" HOOK_EXTRA="-f $HEIGHTLESS_VALUES" ALLOW_PATCH_GUARD_BYPASS=1 PULL_TOKEN_OPTIONAL=1 hook validator "$BADGE_MNEMONIC" >/dev/null 2>&1; then stopped=no; else stopped=yes; fi
check "no token, a private entry without a height: the update refuses, even with the bypass" stopped_saying 'A private version map entry has no height' "$(cat "$S/hook.out")"
args=$(MOCK_CFN_VERSIONS="28366100 $LAST_PUBLIC" HOOK_EXTRA="-f $PRIVATE_VALUES" hook validator "$BADGE_MNEMONIC")
check "no token, private upgrade at a new height: the update goes on" bash -c "[[ '$args' == *'$FALLBACK'* ]]"
args=$(MOCK_CFN_VERSIONS="99999999 $PRIVATE_REF" HOOK_EXTRA="-f $PRIVATE_VALUES" hook validator "$BADGE_MNEMONIC")
check "no token, the upgrade already deployed by an earlier update: the update goes on" bash -c "[[ '$args' == *'$FALLBACK'* ]]"
args=$(MOCK_CFN_NOTFOUND=1 HOOK_EXTRA="-f $PRIVATE_VALUES" hook validator "$BADGE_MNEMONIC")
check "no token, a new install: the update goes on" bash -c "[[ '$args' == *'$FALLBACK'* ]]"
if MOCK_CFN_FAIL=1 HOOK_EXTRA="-f $PRIVATE_VALUES" hook validator "$BADGE_MNEMONIC" >/dev/null 2>&1; then stopped=no; else stopped=yes; fi
check "no token, the deployed version map cannot be read: the update refuses" stopped_saying 'Could not read the deployed version map' "$(cat "$S/hook.out")"
fullnode_guard() {
  (
    cd "$ROOT/hookrepo"
    export TERM=xterm
    # shellcheck disable=SC1091
    source ./scripts/core.sh >/dev/null 2>&1
    NET=mainnet TYPE=fullnode NAME=thornode EXTRA_ARGS="-f ./thornode-stack/mainnet.yaml -f $PUBLIC_VALUES ${HOOK_EXTRA-}"
    pull_fullnode_guard
  )
}
out=$(MOCK_CFN_HEIGHT=100000000 MOCK_CFN_VERSIONS="$DEPLOYED_PUBLIC" HOOK_EXTRA="-f $PRIVATE_VALUES" fullnode_guard 2>&1) && stopped=no || stopped=yes
check "fullnode, private patch of a running height: the update refuses" stopped_saying 'replaces the image this node runs at height 99999999' "$out"
out=$(MOCK_CFN_VERSIONS="$DEPLOYED_RUNNING" HOOK_EXTRA="-f $UNDER_VALUES" fullnode_guard 2>&1) && stopped=no || stopped=yes
check "fullnode, private patch under a newer public upgrade entry: the update refuses" stopped_saying 'replaces the image this node runs at height 28366100' "$out"
out=$(MOCK_CFN_VERSIONS="28366100 $LAST_PUBLIC" HOOK_EXTRA="-f $PRIVATE_VALUES" fullnode_guard 2>&1) && rc=0 || rc=$?
check "fullnode, private upgrade at a new height: banner, the update goes on" grep -q 'will NOT run' <<<"$out"
check "fullnode, private upgrade at a new height: the guard lets the update go on" test "$rc" = 0
out=$(MOCK_CFN_WARN=1 MOCK_CFN_VERSIONS="28366100 $LAST_PUBLIC" HOOK_EXTRA="-f $PRIVATE_VALUES" fullnode_guard 2>&1) && rc=0 || rc=$?
check "a kubectl warning on stderr does not spoil the deployed version map" grep -q 'will NOT run' <<<"$out"
check "a kubectl warning on stderr: the guard lets the update go on" test "$rc" = 0
out=$(fullnode_guard 2>&1) && rc=0 || rc=$?
check "fullnode, public version map: nothing to say" test -z "$out"
check "fullnode, public version map: the guard lets the update go on" test "$rc" = 0
out=$(MOCK_CFN_HEIGHT=100000000 MOCK_CFN_VERSIONS="$DEPLOYED_PUBLIC" HOOK_EXTRA="-f $BIFROST_PRIVATE_VALUES" fullnode_guard 2>&1) && rc=0 || rc=$?
check "fullnode, only bifrost private: nothing to say (a fullnode runs no bifrost)" test -z "$out"
check "fullnode, only bifrost private: the guard lets the update go on" test "$rc" = 0

for type in fullnode daemons; do
  : >"$S/kubectl.log"
  args=$(hook "$type" "$DOG_MNEMONIC")
  check "$type: hook does nothing" bash -c "[[ ! -s '$S/kubectl.log' && '$args' != *releasePullSecret* ]]"
done

printf 'garbage\n' >"$HDIR/zzz.enc"
args=$(hook validator "$DOG_MNEMONIC")
check "a malformed sealed file does not block this node's token" bash -c "[[ '$args' == *releasePullSecret* ]]"
# Sorted right before this node's file (its one token), a file without its final newline must
# not run into it.
GLUED="$HDIR/${DOG_ADDR%?}0.enc"
seal_payload "$DOG_PUB" SECRETMARK-dog-token >"$HDIR/$DOG_ADDR.enc"
seal_payload "$TORNADO_PUB" OTHER-node-token | tr -d '\n' >"$GLUED"
args=$(hook validator "$DOG_MNEMONIC")
check "a sealed file without its final newline does not hide the next file's token" bash -c "[[ \$(printf '%s\n' '$HDIR'/*.enc | grep -A1 -xF '$GLUED' | tail -n 1) == '$HDIR/$DOG_ADDR.enc' && '$args' == *releasePullSecret* ]]"
rm -f "$GLUED"
mv "$HDIR/$DOG_ADDR.enc" "$S/dog.enc"
ln -s "$S/dog.enc" "$HDIR/$DOG_ADDR.enc"
args=$(hook validator "$DOG_MNEMONIC")
check "a symlinked sealed file is not read" bash -c "[[ '$args' != *releasePullSecret* ]] && grep -q 'not a regular file' '$S/hook.out'"
rm "$HDIR/$DOG_ADDR.enc"
mv "$S/dog.enc" "$HDIR/$DOG_ADDR.enc"

mkdir -p "$ROOT/hookrepo/pull-tokens/mainnet/3.22.0-rc1"
args=$(hook validator "$DOG_MNEMONIC")
check "two release directories: no token used" bash -c "grep -q 'More than one release' '$S/hook.out' && [[ '$args' != *releasePullSecret* ]]"

# --- check-pullkey-image.sh ---------------------------------------------------------------

rm -f "$HDIR/zzz.enc"
seal_payload "$DOG_PUB" SECRETMARK-dog-token >"$HDIR/$DOG_ADDR.enc" # one token, as issue writes it
check "check-pullkey-image refuses sealed tokens without a pinned helper" fails_with 'has sealed tokens, but PULLKEY_IMAGE is not pinned' "$ROOT/hookrepo/scripts/check-pullkey-image.sh"
command cp -f "$HDIR/$DOG_ADDR.enc" "$S/dog-enc.bak"
printf '%s' "$(cat "$S/dog-enc.bak")" >"$HDIR/$DOG_ADDR.enc"
check "check-pullkey-image refuses a .enc without its final newline" fails_with "one line of base64 as pullkey seal writes it, not:
pull-tokens/mainnet/3.22.0/$DOG_ADDR.enc" "$ROOT/hookrepo/scripts/check-pullkey-image.sh"
cat "$S/dog-enc.bak" "$S/dog-enc.bak" >"$HDIR/$DOG_ADDR.enc"
check "... or with two lines" fails_with "pull-tokens/mainnet/3.22.0/$DOG_ADDR.enc" "$ROOT/hookrepo/scripts/check-pullkey-image.sh"
printf 'not base64 !!\n' >"$HDIR/$DOG_ADDR.enc"
check "... or a line that is not base64" fails_with "pull-tokens/mainnet/3.22.0/$DOG_ADDR.enc" "$ROOT/hookrepo/scripts/check-pullkey-image.sh"
printf 'AAAA\n' >"$HDIR/$DOG_ADDR.enc"
check "... or base64 too short for a sealed token" fails_with "pull-tokens/mainnet/3.22.0/$DOG_ADDR.enc" "$ROOT/hookrepo/scripts/check-pullkey-image.sh"
printf '%s\n' "$(printf 'A%.0s' {1..133})" >"$HDIR/$DOG_ADDR.enc"
check "... or of a length base64 cannot have" fails_with "pull-tokens/mainnet/3.22.0/$DOG_ADDR.enc" "$ROOT/hookrepo/scripts/check-pullkey-image.sh"
command cp -f "$S/dog-enc.bak" "$HDIR/$DOG_ADDR.enc"
echo 12 >"$HDIR/$DOG_ADDR.id"
check "check-pullkey-image takes the .id next to a sealed file" fails_with 'has sealed tokens, but PULLKEY_IMAGE is not pinned' "$ROOT/hookrepo/scripts/check-pullkey-image.sh"
echo twelve >"$HDIR/$DOG_ADDR.id"
check "check-pullkey-image refuses an .id that holds no token id" fails_with "holds the id of the token sealed in the .enc next to it, not:
pull-tokens/mainnet/3.22.0/$DOG_ADDR.id" "$ROOT/hookrepo/scripts/check-pullkey-image.sh"
echo 12 >"$HDIR/$BANANA_ADDR.id"
rm "$HDIR/$DOG_ADDR.id"
check "check-pullkey-image refuses an .id without its .enc" fails_with "pull-tokens/mainnet/3.22.0/$BANANA_ADDR.id" "$ROOT/hookrepo/scripts/check-pullkey-image.sh"
rm "$HDIR/$BANANA_ADDR.id"
rm -rf "$ROOT/hookrepo/pull-tokens"
check "check-pullkey-image accepts an unpinned helper without sealed tokens" "$ROOT/hookrepo/scripts/check-pullkey-image.sh"
mkdir -p "$ROOT/hookrepo/pull-tokens/mainnet/3.22.0"
touch "$ROOT/hookrepo/pull-tokens/mainnet/3.22.0/aaa.enc"
check "check-pullkey-image refuses a file not named after a node address" bash -c "! '$ROOT/hookrepo/scripts/check-pullkey-image.sh' >'$S/cpi.out' 2>&1 && grep -q 'may only hold' '$S/cpi.out'"
rm "$ROOT/hookrepo/pull-tokens/mainnet/3.22.0/aaa.enc"
touch "$ROOT/hookrepo/pull-tokens/mainnet/3.22.0/aaa.id"
check "check-pullkey-image refuses an .id not named after a node address" bash -c "! '$ROOT/hookrepo/scripts/check-pullkey-image.sh' >'$S/cpi.out' 2>&1 && grep -q 'aaa.id' '$S/cpi.out'"
rm "$ROOT/hookrepo/pull-tokens/mainnet/3.22.0/aaa.id"
touch "$ROOT/hookrepo/pull-tokens/mainnet/3.22.0/sthor1zf3gsk7edzwl9syyefvfhle37cjtql35nd8hd7.enc"
check "check-pullkey-image refuses another net's address" bash -c "! '$ROOT/hookrepo/scripts/check-pullkey-image.sh' >'$S/cpi.out' 2>&1 && grep -q 'may only hold' '$S/cpi.out'"
rm "$ROOT/hookrepo/pull-tokens/mainnet/3.22.0/sthor1zf3gsk7edzwl9syyefvfhle37cjtql35nd8hd7.enc"
ln -s /etc/hostname "$ROOT/hookrepo/pull-tokens/mainnet/3.22.0/$DOG_ADDR.enc"
check "check-pullkey-image refuses a symlink, even one named after a node address" bash -c "! '$ROOT/hookrepo/scripts/check-pullkey-image.sh' >'$S/cpi.out' 2>&1 && grep -q '$DOG_ADDR.enc' '$S/cpi.out'"
rm -rf "$ROOT/hookrepo/pull-tokens"
printf '0%.0s' {1..64} >"$ROOT/hookrepo/ci/images/pullkey/pullkey.sha256"
check "check-pullkey-image refuses a pullkey.sha256 the source does not build" fails_with 'pullkey builds to' "$ROOT/hookrepo/scripts/check-pullkey-image.sh"
cp "$REPO/ci/images/pullkey/pullkey.sha256" "$ROOT/hookrepo/ci/images/pullkey/"
cp "$ROOT/hookrepo/scripts/core.sh" "$S/core.sh.orig"
sed -i.bak 's|^PULLKEY_IMAGE=.*|PULLKEY_IMAGE="registry.gitlab.com/thorchain/devops/node-launcher:pullkey-0.0.1"|' "$ROOT/hookrepo/scripts/core.sh"
check "check-pullkey-image refuses another tag" fails_with 'is not pullkey-' "$ROOT/hookrepo/scripts/check-pullkey-image.sh"
cp "$S/core.sh.orig" "$ROOT/hookrepo/scripts/core.sh"

# A registry with the image CI would publish, and altered ones.
mkdir -p "$ROOT/registry" "$ROOT/layers/good" "$ROOT/layers/evil" "$ROOT/layers/two"
cp "$ROOT/pullkey-linux-amd64" "$ROOT/layers/good/pullkey"
printf 'not pullkey' >"$ROOT/layers/evil/pullkey"
cp "$ROOT/pullkey-linux-amd64" "$ROOT/layers/two/pullkey"
cp "$ROOT/pullkey-linux-amd64" "$ROOT/layers/two/evil"
# As the image build leaves it, whatever the umask here.
chmod 0755 "$ROOT/layers/good/pullkey" "$ROOT/layers/evil/pullkey" "$ROOT/layers/two/pullkey"
blob() { # blob <file>: store it under its digest, print the digest
  local digest
  digest="sha256:$(sha256sum "$1" | awk '{print $1}')"
  cp "$1" "$ROOT/registry/$digest"
  echo "$digest"
}
layer() { # layer <dir>: a gzipped tar of the files in it, stored as a blob
  (cd "$ROOT/layers/$1" && tar -czf "$ROOT/layers/$1.tgz" -- *)
  blob "$ROOT/layers/$1.tgz"
}
config() { # config <entrypoint json> [<rootfs json>]: rootfs names the good layer by default
  jq -n --argjson e "$1" --argjson r "${2:-$GOOD_ROOTFS}" '{architecture: "amd64", os: "linux",
    config: {Entrypoint: $e, Cmd: null, User: "65532:65532"}, rootfs: $r}' >"$ROOT/layers/config.json"
  blob "$ROOT/layers/config.json"
}
manifest() { # manifest <config digest> <layer digest>...
  local cfg=$1
  shift
  jq -n --arg c "$cfg" --args '{schemaVersion: 2, mediaType: "application/vnd.docker.distribution.manifest.v2+json",
    config: {digest: $c}, layers: [$ARGS.positional[] | {mediaType: "application/vnd.docker.image.rootfs.diff.tar.gzip", digest: .}]}' \
    "$@" >"$ROOT/layers/manifest.json"
  blob "$ROOT/layers/manifest.json"
}
GOOD_LAYER=$(layer good)
GOOD_ROOTFS=$(jq -cn --arg d "sha256:$(gzip -dc "$ROOT/layers/good.tgz" | sha256sum | awk '{print $1}')" '{type: "layers", diff_ids: [$d]}')
GOOD=$(manifest "$(config '["/pullkey"]')" "$GOOD_LAYER")
EVIL_ENTRY=$(manifest "$(config '["/evil"]')" "$GOOD_LAYER")
EXTRA_LAYER=$(manifest "$(config '["/pullkey"]')" "$GOOD_LAYER" "$(layer evil)")
WRONG_BINARY=$(manifest "$(config '["/pullkey"]')" "$(layer evil)")
TWO_FILES=$(manifest "$(config '["/pullkey"]')" "$(layer two)")
jq -n --arg m "$GOOD" '{schemaVersion: 2, mediaType: "application/vnd.oci.image.index.v1+json",
  manifests: [{digest: $m, platform: {os: "linux", architecture: "amd64"}}]}' >"$ROOT/layers/index.json"
INDEX=$(blob "$ROOT/layers/index.json")
pinned_check() { # pinned_check <published digest> [<pinned digest>]
  echo "$1" >"$ROOT/registry/tag-pullkey-$(cat "$REPO/ci/images/pullkey/version")"
  sed -i.bak "s|^PULLKEY_IMAGE=.*|PULLKEY_IMAGE=\"$UNPINNED@${2:-$1}\"|" "$ROOT/hookrepo/scripts/core.sh"
  "$ROOT/hookrepo/scripts/check-pullkey-image.sh"
}
check "pinned: the image this source builds passes" pinned_check "$GOOD"
check "pinned: a pin other than the published digest fails" fails_with 'but CI published' pinned_check "$GOOD" "$EVIL_ENTRY"
check "pinned: another entrypoint fails" fails_with 'its config must be' pinned_check "$EVIL_ENTRY"
check "pinned: an extra layer fails" fails_with 'must have exactly one layer' pinned_check "$EXTRA_LAYER"
check "pinned: another binary fails" fails_with 'holds a pullkey with sha256' pinned_check "$WRONG_BINARY"
check "pinned: an extra file in the layer fails" fails_with 'must hold only /pullkey' pinned_check "$TWO_FILES"
check "pinned: an index fails" fails_with 'is not a single image manifest' pinned_check "$INDEX"
FAKE_LAYER="sha256:$(printf 'e%.0s' {1..64})"
cp "$ROOT/layers/good.tgz" "$ROOT/registry/$FAKE_LAYER"
TAMPERED=$(manifest "$(config '["/pullkey"]')" "$FAKE_LAYER")
check "pinned: content that does not match its digest fails" fails_with 'content that does not match' pinned_check "$TAMPERED"
# A node that holds a filesystem under the config's diff_id runs it without unpacking the layer.
OTHER_DIFF="sha256:$(printf 'f%.0s' {1..64})"
check "pinned: a config without rootfs fails" fails_with "its config's rootfs must be the layers" \
  pinned_check "$(manifest "$(config '["/pullkey"]' null)" "$GOOD_LAYER")"
check "pinned: a config whose diff_ids name another filesystem fails" fails_with "its config's rootfs must be the layers" \
  pinned_check "$(manifest "$(config '["/pullkey"]' "{\"type\":\"layers\",\"diff_ids\":[\"$OTHER_DIFF\"]}")" "$GOOD_LAYER")"
check "pinned: a config with an extra diff_id fails" fails_with "its config's rootfs must be the layers" \
  pinned_check "$(manifest "$(config '["/pullkey"]' "$(jq -c --arg d "$OTHER_DIFF" '.diff_ids += [$d]' <<<"$GOOD_ROOTFS")")" "$GOOD_LAYER")"
check "pinned: a config whose rootfs is not of type layers fails" fails_with "its config's rootfs must be the layers" \
  pinned_check "$(manifest "$(config '["/pullkey"]' "$(jq -c '.type = "other"' <<<"$GOOD_ROOTFS")")" "$GOOD_LAYER")"
for media in application/vnd.oci.image.layer.v1.tar application/vnd.oci.image.layer.v1.tar+zstd null; do
  manifest "$(config '["/pullkey"]')" "$GOOD_LAYER" >/dev/null
  jq --argjson m "$(jq -n --arg m "$media" 'if $m == "null" then null else $m end')" '.layers[0].mediaType = $m' \
    "$ROOT/layers/manifest.json" >"$ROOT/layers/case.json"
  check "pinned: a layer whose media type is $media fails" fails_with "its layer's media type must be a gzipped tar" \
    pinned_check "$(blob "$ROOT/layers/case.json")"
done
manifest "$(config '["/pullkey"]')" "$GOOD_LAYER" >/dev/null
jq '.mediaType = "application/vnd.oci.image.manifest.v1+json" | .layers[0].mediaType = "application/vnd.oci.image.layer.v1.tar+gzip"' \
  "$ROOT/layers/manifest.json" >"$ROOT/layers/case.json"
check "pinned: the same image as an OCI manifest passes" pinned_check "$(blob "$ROOT/layers/case.json")"
# Keys the runtime matches ignoring case: jq would check "layers" or "User", and the runtime
# would use the last of the keys that match.
EVIL_LAYER=$(layer evil)
GOOD_CONFIG=$(config '["/pullkey"]')
printf '{"schemaVersion":2,"mediaType":"application/vnd.docker.distribution.manifest.v2+json","config":{"digest":"%s"},"layers":[{"digest":"%s"}],"Layers":[{"digest":"%s"}]}' \
  "$GOOD_CONFIG" "$GOOD_LAYER" "$EVIL_LAYER" >"$ROOT/layers/case.json"
check "pinned: a manifest with layers and Layers fails" fails_with 'keys are ASCII and differ in more than case' pinned_check "$(blob "$ROOT/layers/case.json")"
printf '{"schemaVersion":2,"config":{"digest":"%s"},"layers":[{"digest":"%s","Digest":"%s"}]}' \
  "$GOOD_CONFIG" "$GOOD_LAYER" "$EVIL_LAYER" >"$ROOT/layers/case.json"
check "pinned: a layer with digest and Digest fails" fails_with 'keys are ASCII and differ in more than case' pinned_check "$(blob "$ROOT/layers/case.json")"
printf '{"schemaVersion":2,"config":{"digest":"%s"},"layers":[{"digest":"%s"}],"layer\\u017f":[{"digest":"%s"}]}' \
  "$GOOD_CONFIG" "$GOOD_LAYER" "$EVIL_LAYER" >"$ROOT/layers/case.json"
check "pinned: a key the runtime folds into layers (a long s) fails" fails_with 'keys are ASCII and differ in more than case' pinned_check "$(blob "$ROOT/layers/case.json")"
manifest "$GOOD_CONFIG" "$GOOD_LAYER" >/dev/null
cat "$ROOT/layers/manifest.json" "$ROOT/layers/manifest.json" >"$ROOT/layers/case.json"
check "pinned: a manifest of two JSON values fails" fails_with 'must be one JSON document' pinned_check "$(blob "$ROOT/layers/case.json")"
jq -n '{architecture: "amd64", os: "linux", config: {Entrypoint: ["/pullkey"], Cmd: null, User: "65532:65532", user: "0"}}' >"$ROOT/layers/config.json"
check "pinned: a config with User and user fails" fails_with 'its config must be one JSON document' pinned_check "$(manifest "$(blob "$ROOT/layers/config.json")" "$GOOD_LAYER")"
jq -n '{architecture: "amd64", os: "linux", config: {Entrypoint: ["/pullkey"], cmd: ["/evil"], User: "65532:65532"}}' >"$ROOT/layers/config.json"
check "pinned: a CMD under another case fails" fails_with 'its config must be linux/amd64, ENTRYPOINT ["/pullkey"], no CMD' pinned_check "$(manifest "$(blob "$ROOT/layers/config.json")" "$GOOD_LAYER")"
jq -n --arg c "$GOOD_CONFIG" --arg l "$GOOD_LAYER" '{MediaType: "application/vnd.oci.image.index.v1+json", schemaVersion: 2,
  config: {digest: $c}, layers: [{digest: $l}]}' >"$ROOT/layers/case.json"
check "pinned: an index media type under another case fails" fails_with 'is not a single image manifest' pinned_check "$(blob "$ROOT/layers/case.json")"
check "pinned: the image this source builds still passes" pinned_check "$GOOD"
mkdir -p "$ROOT/layers/owner"
cp "$ROOT/pullkey-linux-amd64" "$ROOT/layers/owner/pullkey"
chmod 0700 "$ROOT/layers/owner/pullkey"
check "pinned: a /pullkey only its owner may run fails" fails_with 'its /pullkey must be a regular file with mode 0755' \
  pinned_check "$(manifest "$GOOD_CONFIG" "$(layer owner)")"
chmod 4755 "$ROOT/layers/owner/pullkey"
check "pinned: a setuid /pullkey fails" fails_with 'its /pullkey must be a regular file with mode 0755' \
  pinned_check "$(manifest "$GOOD_CONFIG" "$(layer owner)")"
cp "$S/core.sh.orig" "$ROOT/hookrepo/scripts/core.sh"

# --- after the release ----------------------------------------------------------------------

: >"$S/events"
args=$(HOOK_EXTRA="-f $PRIVATE_VALUES" PULL_TOKEN_OPTIONAL=1 hook validator "$DOG_MNEMONIC")
check "no pull-tokens directory: keyring-init falls back, nothing deleted before the upgrade" bash -c "! grep -q 'kubectl delete secret' '$S/events' && [[ '$args' != *releasePullSecret* && '$args' == *'$FALLBACK'* ]]"
args=$(HOOK_UPGRADE=1 hook validator "$DOG_MNEMONIC")
check "no pull-tokens directory: the stale Secret goes after the upgrade" grep -q 'kubectl delete secret thornode-private-pull' "$S/events"
# The deploy functions themselves: the stale Secret goes only after a confirmed, successful upgrade.
deploy() { # deploy <validator|genesis> <helm upgrade status> [answer to the confirmation]
  : >"$S/events"
  (
    cd "$ROOT/hookrepo"
    export TERM=xterm MOCK_MNEMONIC=$DOG_MNEMONIC
    if [[ -n ${3-} ]]; then unset TC_NO_CONFIRM; else export TC_NO_CONFIRM=1; fi
    # shellcheck disable=SC1091
    source ./scripts/core.sh >/dev/null 2>&1
    HELM_UPGRADE_STATUS=$2
    # shellcheck disable=SC2317 # called by deploy_<type>
    helm() { # the real helm renders the version map; diff and upgrade are recorded
      case $1 in
        diff | upgrade)
          echo "helm $1" >>"$S/events"
          [[ $1 != upgrade ]] || return "$HELM_UPGRADE_STATUS"
          ;;
        *) command helm "$@" ;;
      esac
    }
    NET=mainnet TYPE=$1 NAME=thornode EXTRA_ARGS=''
    "deploy_$1" <<<"${3-}"
  ) >/dev/null 2>&1 || true
}
dropped_after_upgrade() {
  awk '/^helm upgrade/ { u = NR } /^kubectl delete secret thornode-private-pull/ { d = NR } END { exit !(u && d > u) }' "$S/events"
}
for type in validator genesis; do
  deploy "$type" 0
  check "deploy_$type: the stale Secret goes after a successful upgrade" dropped_after_upgrade
  deploy "$type" 1
  check "deploy_$type: a failed upgrade keeps it" bash -c "grep -q '^helm upgrade' '$S/events' && ! grep -q 'delete secret' '$S/events'"
  deploy "$type" 0 n
  check "deploy_$type: a declined confirmation keeps it, and does not upgrade" bash -c "grep -q '^helm diff' '$S/events' && ! grep -q '^helm upgrade' '$S/events' && ! grep -q 'delete secret' '$S/events'"
done

update_run() { # update_run <helm upgrade status>: make update keeping deployed entries (the
  # bypass), with the real menu.sh, then core.sh sourced again as scripts/set-version.sh does;
  # prints the version map file
  : >"$S/events"
  cp "$REPO/scripts/menu.sh" "$ROOT/hookrepo/scripts/menu.sh"
  (
    cd "$ROOT/hookrepo"
    export TERM=xterm MOCK_MNEMONIC=$BADGE_MNEMONIC TC_NO_CONFIRM=1 MOCK_CFN_HEIGHT=100000000 \
      MOCK_CFN_VERSIONS=$DEPLOYED_PUBLIC ALLOW_PATCH_GUARD_BYPASS=1 PULL_TOKEN_OPTIONAL=1
    # shellcheck disable=SC1091
    source ./scripts/core.sh >/dev/null 2>&1
    HELM_UPGRADE_STATUS=$1
    # shellcheck disable=SC2317 # called by deploy_validator
    helm() { # the real helm renders; upgrade records the version map file it is given
      case $1 in
        diff) ;;
        upgrade)
          grep -o '[^ ]*/node-launcher-versions\.[A-Za-z0-9]*' <<<"$*" >>"$S/events" || true
          return "$HELM_UPGRADE_STATUS"
          ;;
        *) command helm "$@" ;;
      esac
    }
    NET=mainnet TYPE=validator NAME=thornode EXTRA_ARGS="-f ./thornode-stack/mainnet.yaml -f $PUBLIC_VALUES -f $PRIVATE_VALUES"
    deploy_validator >/dev/null 2>&1 || true
    # shellcheck disable=SC1091
    source ./scripts/core.sh >/dev/null 2>&1
  ) 2>/dev/null || true
  printf '#!/usr/bin/env bash\n' >"$ROOT/hookrepo/scripts/menu.sh"
  grep -m 1 'node-launcher-versions' "$S/events" || true
}
file=$(update_run 0)
check "make update keeping deployed entries: the version map file is gone once it ends, though core.sh is sourced again after the deploy" bash -c "[[ -n '$file' && ! -e '$file' ]]"
file=$(update_run 1)
check "a failed upgrade: the version map file is gone too" bash -c "[[ -n '$file' && ! -e '$file' ]]"

# Maintenance commands start a pod of their own with the node's image: during a private release
# it needs the pull Secrets of the pod it stands in for, or a worker without the image cached
# cannot pull it, after the command has already stopped the node.
mkdir -p "$ROOT/maintrepo/scripts"
for f in core.sh menu.sh debug.sh export-state.sh hard-reset-thornode.sh; do
  cp "$REPO/scripts/$f" "$ROOT/maintrepo/scripts/"
done
maint() { # maint <script> [<keys>]: run it as make would, answering its menus with <keys>
  local rc
  : >"$S/overrides.json"
  : >"$S/maint.log"
  (cd "$ROOT/maintrepo" && printf '%b' "${2-}" |
    TERM=xterm TC_NO_CONFIRM=1 NET=mainnet NAME=thornode no_tty "./scripts/$1" >"$S/maint.out" 2>&1) && rc=0 || rc=$?
  echo "$rc" >"$S/maint.rc"
}
pulls_with() { # pulls_with <Secret>...: the pod the command started has exactly these pull Secrets
  # shellcheck disable=SC2016 # a jq program
  jq_true --args '.spec.imagePullSecrets == [$ARGS.positional[] | {name: .}]' "$@" <"$S/overrides.json"
}
runs() { # runs <image>: the pod the command started runs this image
  [[ $(jq -r '.spec.containers[0].image' "$S/overrides.json") == "$1" ]]
}
stops_around() { # stops_around <stop> <start>: the command stopped the node, ran its pod, started the node, and exited 0
  [[ $(cat "$S/maint.rc") == 0 && $(cat "$S/maint.log") == "$1"$'\n'run$'\n'"$2" ]]
}
STOP_THORNODE='patch thornode {"thornode-0":{"disable":"Pod"}}'
START_THORNODE='patch thornode {"thornode-0":null}'
PRIVATE_IMAGE=$PULL_REPO:mainnet-3.22.0@sha256:$AAAA
maint hard-reset-thornode.sh
check "make hard-reset-thornode without a thornode-0 pod: stops nothing" bash -c "[[ \$(cat '$S/maint.rc') != 0 && ! -s '$S/maint.log' ]] && grep -q 'Cannot read the image thornode-0 runs' '$S/maint.out'"
jq -n --arg i "$PRIVATE_IMAGE" '{spec: {containers: [{name: "node", image: $i}],
  imagePullSecrets: [{name: "thornode-private-pull"}]}}' >"$S/pod.json"
maint hard-reset-thornode.sh
check "make hard-reset-thornode: its pod has the node's pull Secret" pulls_with thornode-private-pull
check "make hard-reset-thornode: stops the node while its pod runs" stops_around "$STOP_THORNODE" "$START_THORNODE"
jq -n --arg i "$PRIVATE_IMAGE" '{spec: {chain: {versions: [{height: 1, image: $i}]},
  podTemplate: {containers: [{name: "node", image: $i}], imagePullSecrets: [{name: "regcred"}, {name: "thornode-private-pull"}]},
  additionalVersionedPods: [{name: "bifrost", containers: [{name: "bifrost", image: $i}],
    imagePullSecrets: [{name: "thornode-private-pull"}]}]}}' >"$S/cfn.json"
maint export-state.sh
check "make export-state: its pod has the node's pull Secret" pulls_with thornode-private-pull
check "make export-state: its pod runs the node's image" runs "$PRIVATE_IMAGE"
check "make export-state: stops the node while its pod runs" stops_around "$STOP_THORNODE" "$START_THORNODE"
# Menus: the kind (down to cosmosfullnode), the cosmosfullnode, the component, the image.
maint debug.sh '\033[B\n\n\n\n'
check "make debug on thornode: its pod has thornode's pull Secrets" pulls_with regcred thornode-private-pull
check "make debug on thornode: its pod runs the node's image" runs "$PRIVATE_IMAGE"
check "make debug on thornode: stops thornode while its pod runs" stops_around "$STOP_THORNODE" "$START_THORNODE"
maint debug.sh '\033[B\n\n\033[B\n\n'
check "make debug on bifrost: its pod has bifrost's pull Secrets" pulls_with thornode-private-pull
check "make debug on bifrost: its pod runs the node's image" runs "$PRIVATE_IMAGE"
check "make debug on bifrost: stops bifrost while its pod runs" stops_around \
  'patch thornode {"bifrost-0":{"disable":"Pod"}}' 'patch thornode {"bifrost-0":null}'
jq -n --arg i "$LAST_PUBLIC" '{spec: {containers: [{name: "node", image: $i}]}}' >"$S/pod.json"
maint export-state.sh
check "make export-state on a node without pull Secrets: its pod has none" pulls_with
check "make export-state on a node without pull Secrets: its pod runs the node's image" runs "$LAST_PUBLIC"
check "make export-state on a node without pull Secrets: stops the node while its pod runs" stops_around "$STOP_THORNODE" "$START_THORNODE"
jq -n --arg i "$PRIVATE_IMAGE" '{spec: {template: {spec: {containers: [{name: "midgard", image: $i}],
  imagePullSecrets: [{name: "regcred"}]}}}}' >"$S/deploy.json"
# Menus: the kind (deployment), the deployment, the image.
maint debug.sh '\n\n\n'
check "make debug on a deployment: its pod has the deployment's pull Secrets" pulls_with regcred
check "make debug on a deployment: its pod runs the deployment's image" runs "$PRIVATE_IMAGE"
check "make debug on a deployment: scales it down while its pod runs" stops_around \
  'scale --replicas=0 deploy/midgard --timeout=5m' 'scale --replicas=1 deploy/midgard --timeout=5m'

mkdir -p "$ROOT/statusrepo/scripts" "$ROOT/statusrepo/thornode-stack"
cp "$REPO/scripts/core.sh" "$ROOT/hookrepo/scripts/menu.sh" "$ROOT/statusrepo/scripts/"
cp "$PUBLIC_VALUES" "$ROOT/statusrepo/thornode-stack/mainnet.yaml"
echo "      image: $PULL_REPO:mainnet-3.22.0@sha256:$AAAA" >>"$ROOT/statusrepo/thornode-stack/mainnet.yaml"
status_warning() { # status_warning <live version map: "<height> <image> [bifrost=<image>]" lines> [<repository copy>]
  (
    cd "${2:-$ROOT/hookrepo}"
    export TERM=xterm MOCK_CFN_VERSIONS=$1
    # shellcheck disable=SC1091
    source ./scripts/core.sh >/dev/null 2>&1
    NET=mainnet NAME=thornode
    pull_private_refs_warning 2>&1
  )
}
out=$(status_warning "1 $LAST_PUBLIC"$'\n'"99999999 $PULL_REPO:mainnet-3.22.0@sha256:$AAAA")
check "make status warns once the version map no longer uses the private image" grep -q 'still runs the private release image' <<<"$out"
out=$(status_warning "1 $LAST_PUBLIC"$'\n'"99999999 $LAST_PUBLIC bifrost=$PULL_REPO:mainnet-3.22.0-bifrost@sha256:$BBBB")
check "make status warns about a private bifrost image too" grep -q 'still runs the private release image' <<<"$out"
out=$(status_warning "1 $LAST_PUBLIC")
check "make status is quiet once it does not" test -z "$out"
out=$(status_warning "1 $LAST_PUBLIC"$'\n'"99999999 $PULL_REPO:mainnet-3.22.0@sha256:$AAAA" "$ROOT/statusrepo")
check "make status is quiet while the version map still uses the private image" test -z "$out"

# --- check-thornode-images.sh -------------------------------------------------------------------

# Stand-ins for scripts/gitlab.sh and for the python yq the check uses (jq over YAML): these
# checks stop before any registry or docker call.
CTI="$ROOT/ctirepo"
mkdir -p "$CTI/scripts" "$CTI/thornode-stack" "$ROOT/ctibin"
cp "$REPO/scripts/check-thornode-images.sh" "$CTI/scripts/"
echo 'gitlab_registry_token() { echo token; }' >"$CTI/scripts/gitlab.sh"
cat >"$ROOT/ctibin/yq" <<'EOF'
#!/usr/bin/env bash
args=("$@")
file=${args[-1]}
unset 'args[-1]'
python3 -c 'import json, sys, yaml; json.dump(yaml.safe_load(open(sys.argv[1])), sys.stdout)' "$file" | jq "${args[@]}"
EOF
chmod +x "$ROOT/ctibin/yq"
printf 'thornode:\n  versions: []\n' >"$CTI/thornode-stack/stagenet.yaml"
version_map() { # version_map <bifrost reference>: a private release CI cannot read
  printf 'thornode:\n  versions:\n    - height: 1\n      image: %s\n      containers:\n        bifrost: %s\n' \
    "$PULL_REPO:mainnet-3.22.0@sha256:$AAAA" "$1" >"$CTI/thornode-stack/mainnet.yaml"
}
cti() {
  (cd "$CTI" && env -u CI_JOB_TOKEN PATH="$ROOT/ctibin:$PATH" sh ./scripts/check-thornode-images.sh)
}
version_map "$PULL_REPO:mainnet-3.22.0-bifrost"
check "check-thornode-images refuses an unpinned image CI cannot read (not a warning)" fails_with 'Not pinned: an image of the version map needs a tag and an @sha256:<64 hex digits> digest' cti
version_map "$PULL_REPO@sha256:$BBBB"
check "... and a digest without a tag" fails_with 'Not pinned' cti
version_map "$PULL_REPO:mainnet-3.22.0-bifrost@sha256:${BBBB:0:63}"
check "... and a digest of other than 64 hex digits" fails_with 'Not pinned' cti
version_map "$PULL_REPO:mainnet-3.22.0-bifrost@sha256:$BBBB"
cti >"$S/cti.out" 2>&1 && rc=0 || rc=$?
check "a pinned private image CI cannot read is a warning (exit 77)" bash -c "[[ $rc == 77 ]] && [[ \$(grep -c 'Not checked: CI cannot read this private release image' '$S/cti.out') == 2 ]]"

echo
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
