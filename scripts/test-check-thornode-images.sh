#!/bin/sh
set -eu

# Load only the function so the check runs without Docker or network access.
CHECK_IMAGE=$(sed -n '/^check_image() {/,/^# check <values-file>/p' "$(dirname "$0")/check-thornode-images.sh")
# The range ends at a comment; if that moves, it would run to the end of the file.
printf '%s\n' "$CHECK_IMAGE" | tail -n 1 | grep -qx '# check <values-file> <network>' || {
  echo "check_image end marker not found in check-thornode-images.sh" >&2
  exit 1
}
eval "$CHECK_IMAGE"

TEST_DIR=$(mktemp -d)
trap 'rm -rf "$TEST_DIR"' EXIT
sleep() { echo "$1" >>"$TEST_DIR/sleeps"; }

# check_image takes only a pinned registry.gitlab.com/thorchain/thornode image.
DIGEST=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
TEST_IMAGE="registry.gitlab.com/thorchain/thornode:mainnet-1.2.3@sha256:$DIGEST"
gitlab_registry_digest() { echo "sha256:$DIGEST"; }
docker() { echo '{"version":"1.2.3","build_tags":"mainnet","commit":"image-commit"}'; }
yq() { jq "$@"; }
curl() {
  case "$*" in
    */commits/v1.2.3)
      printf '%s' "$TAG_RESPONSE"
      [ -n "$TAG_RESPONSE" ] || return 22
      ;;
    *)
      echo call >>"$TEST_DIR/calls"
      ATTEMPT=$(wc -l <"$TEST_DIR/calls" | tr -d ' ')
      STATUS=$(printf '%s\n' "$IMAGE_STATUSES" | cut -d ' ' -f "$ATTEMPT")
      case "$STATUS" in
        000)
          printf 000
          return 7
          ;;
        transport404)
          printf 404
          return 7
          ;;
        *) printf '%s' "$STATUS" ;;
      esac
      ;;
  esac
}

# Variables used by the loaded function.
# shellcheck disable=SC2034
RED='' RESET='' REGISTRY=test TOKEN=test
for TAG_RESPONSE in '{"id":"image-commit"}' '{"id":"tag-commit"}' '{"message":"404 Commit Not Found"}' '{"id":null}' '' 'invalid json'; do
  for IMAGE_STATUSES in 200 404 '503 200' '429 404' '000 200' 503 401 000 transport404; do
    : >"$TEST_DIR/calls"
    : >"$TEST_DIR/sleeps"
    IMAGE_STATUS=${IMAGE_STATUSES##* }
    OUTPUT=$(
      set +e
      HAS_WARNINGS=0
      check_image "$TEST_IMAGE" mainnet
      echo "warnings=$HAS_WARNINGS"
    )
    case "$TAG_RESPONSE" in
      '{"id":"image-commit"}')
        EXPECTED='warnings=0'
        EXPECTED_CALLS=0
        ;;
      *)
        printf '%s\n' "$OUTPUT" | grep -q 'warnings=1'
        if [ "$IMAGE_STATUS" = 404 ]; then
          EXPECTED='Could not fetch image commit from repo'
        elif [ "$IMAGE_STATUS" = 200 ] && [ "$TAG_RESPONSE" != '{"id":"tag-commit"}' ]; then
          EXPECTED='Could not fetch tag v1.2.3 from repo'
          if printf '%s\n' "$OUTPUT" | grep -Fq 'Commit mismatch:'; then
            exit 1
          fi
        elif [ "$IMAGE_STATUS" = 200 ]; then
          EXPECTED='Commit mismatch:'
        else
          EXPECTED='Could not verify image commit from repo'
          if printf '%s\n' "$OUTPUT" | grep -Eq 'Commit mismatch:|may be from a private patch'; then
            exit 1
          fi
        fi
        case "$IMAGE_STATUSES" in
          200 | 404) EXPECTED_CALLS=1 ;;
          *' '*) EXPECTED_CALLS=2 ;;
          *) EXPECTED_CALLS=10 ;;
        esac
        printf '%s\n' "$OUTPUT" | grep -q "$EXPECTED"
        case "$TAG_RESPONSE" in
          '{"id":"tag-commit"}') EXPECTED='tag-commit' ;;
          *) [ "$IMAGE_STATUS" = 200 ] || EXPECTED='unavailable (tag not found or lookup failed)' ;;
        esac
        ;;
    esac
    printf '%s\n' "$OUTPUT" | grep -Fq "$EXPECTED"
    CALLS=$(wc -l <"$TEST_DIR/calls")
    [ "$CALLS" -eq "$EXPECTED_CALLS" ]
    EXPECTED_SLEEPS=$((EXPECTED_CALLS > 0 ? EXPECTED_CALLS - 1 : 0))
    SLEEPS=$(wc -l <"$TEST_DIR/sleeps")
    [ "$SLEEPS" -eq "$EXPECTED_SLEEPS" ]
    if grep -vx 5 "$TEST_DIR/sleeps"; then
      exit 1
    fi
  done
done
echo 'Tag lookup checks passed.'
