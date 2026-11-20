#!/usr/bin/env bash
# verify-pullkey-image.sh <registry URL> <repository> <digest> [<bearer token>]
#
# Checks that an image is exactly the pullkey image this source builds, not just one that
# contains the right /pullkey: a single linux/amd64 image manifest (no index, whose other
# platforms nothing checks), one layer, a gzipped tar that holds only /pullkey, mode 0755, with
# the sha256 in ci/images/pullkey/pullkey.sha256, and a config that runs /pullkey as 65532 and
# nothing else and whose rootfs names that layer.
# shellcheck disable=SC2310,SC2312 # every failure is checked explicitly (|| fail)
set -euo pipefail

cd "$(dirname "$0")/.."
URL=$1 REPOSITORY=$2 DIGEST=$3 TOKEN=${4-}
WANT=$(cat ci/images/pullkey/pullkey.sha256)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

fail() {
  echo "$REPOSITORY@$DIGEST: $*"
  exit 1
}

ACCEPT="application/vnd.oci.image.index.v1+json,application/vnd.oci.image.manifest.v1+json"
ACCEPT="$ACCEPT,application/vnd.docker.distribution.manifest.list.v2+json,application/vnd.docker.distribution.manifest.v2+json"
get() {
  curl -sfL ${TOKEN:+-H "Authorization: Bearer $TOKEN"} -H "Accept: $ACCEPT" "$URL/v2/$REPOSITORY/$1"
}

# Each download must hash to the digest it was asked for.
digest_ok() {
  [[ "sha256:$(sha256sum "$1" | awk '{print $1}')" == "$2" ]] || fail "the registry served content that does not match $2"
}

# The runtime reads the manifest and the config with Go's encoding/json, which takes a key for a
# field whatever its case ("Layers" for "layers", and by Unicode folding even U+017F for "s" or
# U+212A for "k"), and the last of several keys that match one field. jq reads only the exact
# key, so keys that differ from the runtime's in case could show this check other layers or
# another entrypoint than the runtime runs. A document must be one JSON value whose keys are
# printable ASCII and distinct ignoring case, and this check reads it with its keys in lower
# case, the way the runtime matches them.
lower_keys() { # lower_keys <file> <what>: writes <file>.lc
  jq -s 'if length == 1 and all(.[0] | .. | objects | keys_unsorted;
    all(.[]; test("^[ -~]*$")) and (map(ascii_downcase) | unique | length) == length)
    then .[0] | walk(if type == "object" then with_entries(.key |= ascii_downcase) else . end)
    else error("ambiguous keys") end' "$1" >"$1.lc" 2>/dev/null ||
    fail "its $2 must be one JSON document whose keys are ASCII and differ in more than case"
}

get "manifests/$DIGEST" >"$WORK/manifest" || fail "cannot read the manifest"
digest_ok "$WORK/manifest" "$DIGEST"
lower_keys "$WORK/manifest" manifest
jq -e '(.manifests | not) and (.mediatype == null or .mediatype == "application/vnd.docker.distribution.manifest.v2+json"
  or .mediatype == "application/vnd.oci.image.manifest.v1+json")' "$WORK/manifest.lc" >/dev/null ||
  fail "is not a single image manifest (an index or manifest list is refused)"
[[ $(jq '.layers | length' "$WORK/manifest.lc") == 1 ]] || fail "must have exactly one layer"
# The runtime unpacks the layer as its media type says: this check reads it as a gzipped tar.
jq -e '.layers[0].mediatype == "application/vnd.docker.image.rootfs.diff.tar.gzip"
  or .layers[0].mediatype == "application/vnd.oci.image.layer.v1.tar+gzip"' "$WORK/manifest.lc" >/dev/null ||
  fail "its layer's media type must be a gzipped tar"

CONFIG_DIGEST=$(jq -r .config.digest "$WORK/manifest.lc")
get "blobs/$CONFIG_DIGEST" >"$WORK/config" || fail "cannot read the image config"
digest_ok "$WORK/config" "$CONFIG_DIGEST"
lower_keys "$WORK/config" config
jq -e '.os == "linux" and .architecture == "amd64" and .config.entrypoint == ["/pullkey"]
  and .config.cmd == null and .config.user == "65532:65532"' "$WORK/config.lc" >/dev/null ||
  fail 'its config must be linux/amd64, ENTRYPOINT ["/pullkey"], no CMD, USER 65532:65532'

LAYER_DIGEST=$(jq -r '.layers[0].digest' "$WORK/manifest.lc")
get "blobs/$LAYER_DIGEST" >"$WORK/layer" || fail "cannot read its layer"
digest_ok "$WORK/layer" "$LAYER_DIGEST"
[[ $(tar -tzf "$WORK/layer") == pullkey ]] || fail "its layer must hold only /pullkey"
# The pod runs it as 65532 with no capabilities (scripts/core.sh pullkey_pod_spec): a /pullkey
# only its owner may run would pass every other check here, then fail to start.
[[ $(tar -tvzf "$WORK/layer" | awk '{print $1}') == -rwxr-xr-x ]] ||
  fail "its /pullkey must be a regular file with mode 0755"
tar -xzOf "$WORK/layer" pullkey >"$WORK/pullkey"
INSIDE=$(sha256sum "$WORK/pullkey" | awk '{print $1}')
[[ $INSIDE == "$WANT" ]] || fail "holds a pullkey with sha256 $INSIDE, not the $WANT this source builds"
# The runtime finds the unpacked layer by the config's rootfs.diff_ids, and a node that already
# holds a filesystem under that id runs it without unpacking this layer.
gzip -dc "$WORK/layer" >"$WORK/layer.tar" || fail "its layer must be one gzipped tar"
DIFF_ID="sha256:$(sha256sum "$WORK/layer.tar" | awk '{print $1}')"
jq -e --arg d "$DIFF_ID" '.rootfs.type == "layers" and .rootfs.diff_ids == [$d]' "$WORK/config.lc" >/dev/null ||
  fail "its config's rootfs must be the layers [$DIFF_ID], its layer unpacked"
echo "$REPOSITORY@$DIGEST is the pullkey image this source builds"
