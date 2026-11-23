#!/usr/bin/env bash
# The pullkey image reads node mnemonics (scripts/core.sh setup_pull_secret), so the image that
# PULLKEY_IMAGE pins must hold exactly the binary built from this source:
# - the source builds (ci/images/pullkey/make-binary.sh, reproducible) to pullkey.sha256;
# - the pinned digest is what CI published as pullkey-<version>, and it is exactly the image
#   this source builds (scripts/verify-pullkey-image.sh), so a registry push of another image
#   under that tag cannot pass;
# - sealed tokens in pull-tokens/ need a pinned image, or no node could open them.
set -euo pipefail

cd "$(dirname "$0")/.."
# shellcheck source=scripts/gitlab.sh
. ./scripts/gitlab.sh

REGISTRY="thorchain/devops/node-launcher"
IMAGE=$(sed -n 's/^PULLKEY_IMAGE="\(.*\)"$/\1/p' scripts/core.sh)
TAG="pullkey-$(cat ci/images/pullkey/version)"
WANT=$(cat ci/images/pullkey/pullkey.sha256)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

ci/images/pullkey/make-binary.sh "$WORK/pullkey"
BUILT=$(sha256sum "$WORK/pullkey" | awk '{print $1}')
if [[ $BUILT != "$WANT" ]]; then
  echo "pullkey builds to $BUILT, but ci/images/pullkey/pullkey.sha256 says $WANT: update it with the source"
  exit 1
fi

# Anyone can seal to a node's public key, and nodes try every .enc file of the release: only
# regular files named after a node address of their net may sit there (no symlinks, which could
# point anywhere on the operator's machine). The .id next to a .enc names the token sealed in it.
BAD=$({
  find pull-tokens ! -type d ! -type f 2>/dev/null
  find pull-tokens -type f 2>/dev/null | grep -vE '^pull-tokens/(mainnet/[^/]+/thor|stagenet/[^/]+/sthor|chainnet/[^/]+/cthor)1[02-9ac-hj-np-z]{38}\.(enc|id)$'
} || true)
if [[ -n $BAD ]]; then
  echo "pull-tokens/ may only hold <net>/<release>/<node address>.enc and .id regular files, not:"
  echo "$BAD"
  exit 1
fi
BAD=$(find pull-tokens -type f -name '*.id' 2>/dev/null | while read -r ID; do
  [[ -f ${ID%.id}.enc && $(<"$ID") =~ ^[0-9]+$ ]] || echo "$ID"
done || true)
if [[ -n $BAD ]]; then
  echo "a .id in pull-tokens/ holds the id of the token sealed in the .enc next to it, not:"
  echo "$BAD"
  exit 1
fi
# A .enc holds one sealed token as pullkey seal writes it: one line of base64, with its newline,
# of 97 bytes of ECIES overhead and a token of 1 byte to 64 KiB (132 to 87512 characters).
# pullkey derives the same bounds (maxSealedLine), and its TestSealedLineBounds checks these two.
BAD=$(find pull-tokens -type f -name '*.enc' 2>/dev/null | while read -r ENC; do
  LINE=$(<"$ENC")
  if [[ $(wc -l <"$ENC") -ne 1 || -n $(tail -c 1 "$ENC") || ! $LINE =~ ^[A-Za-z0-9+/]+={0,2}$ ]] ||
    ((${#LINE} % 4 != 0 || ${#LINE} < 132 || ${#LINE} > 87512)); then
    echo "$ENC"
  fi
done || true)
if [[ -n $BAD ]]; then
  echo "a .enc in pull-tokens/ holds one sealed token, one line of base64 as pullkey seal writes it, not:"
  echo "$BAD"
  exit 1
fi

if [[ $IMAGE != "registry.gitlab.com/$REGISTRY:$TAG" && $IMAGE != "registry.gitlab.com/$REGISTRY:$TAG@sha256:"* ]]; then
  echo "PULLKEY_IMAGE ($IMAGE) is not $TAG from the node-launcher registry"
  exit 1
fi
if [[ $IMAGE != *@sha256:* ]]; then
  SEALED=$(find pull-tokens -name '*.enc' -print -quit 2>/dev/null || true)
  if [[ -n $SEALED ]]; then
    echo "pull-tokens/ has sealed tokens, but PULLKEY_IMAGE is not pinned: no node could open them"
    exit 1
  fi
  echo "$TAG is not pinned yet: pin its digest once CI has published it"
  exit 0
fi

PIN="sha256:${IMAGE##*@sha256:}"
TOKEN=$(gitlab_registry_token "$REGISTRY")
DIGEST=$(gitlab_registry_digest "$REGISTRY" "$TAG" "$TOKEN")
if [[ $DIGEST != "$PIN" ]]; then
  echo "PULLKEY_IMAGE is pinned to $PIN, but CI published $TAG as ${DIGEST:-nothing}"
  exit 1
fi

# The pinned image itself: one platform, one layer holding only this /pullkey, and a config that
# runs it (not a trojan entrypoint next to a genuine /pullkey).
./scripts/verify-pullkey-image.sh https://registry.gitlab.com "$REGISTRY" "$PIN" "$TOKEN"
echo "PULLKEY_IMAGE matches the published $TAG"
