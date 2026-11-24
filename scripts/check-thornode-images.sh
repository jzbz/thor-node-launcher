#!/bin/sh

RED=$(printf '\033[31m')
RESET=$(printf '\033[0m')
HAS_WARNINGS=0

. ./scripts/gitlab.sh

# get auth for container registry
REGISTRY=thorchain/thornode
TOKEN=$(gitlab_registry_token $REGISTRY)

# A registry token for a private release-pull project (docs/Private-Image-Pull.md) from this
# job's token, or nothing. It can read the project only once node-launcher is on that
# project's CI/CD job token allowlist.
private_registry_token() {
  [ -n "${CI_JOB_TOKEN-}" ] || return 0
  curl -s -u "gitlab-ci-token:$CI_JOB_TOKEN" \
    "https://gitlab.com/jwt/auth?service=container_registry&scope=repository:$1:pull" | jq -r '.token // empty'
}

# manifest_status <repository> <tag> <token>: 200 readable, 401/403 no access, 404 no such tag.
manifest_status() {
  curl -s -o /dev/null -w '%{http_code}' -I -H "Authorization: Bearer $3" \
    -H "Accept: application/vnd.oci.image.index.v1+json,application/vnd.oci.image.manifest.v1+json,application/vnd.docker.distribution.manifest.list.v2+json,application/vnd.docker.distribution.manifest.v2+json" \
    "https://registry.gitlab.com/v2/$1/manifests/$2"
}

# check_image <image_url> <expected_network>
check_image() {
  IMAGE="$1"
  EXPECTED_NETWORK="$2"

  # A tag and a pinned digest, before anything else: a private image CI cannot read is only a
  # warning below.
  if ! echo "$IMAGE" | grep -qE '^[^@]+:[^@/]+@sha256:[0-9a-f]{64}$'; then
    echo "Error: $IMAGE"
    echo "Not pinned: an image of the version map needs a tag and an @sha256:<64 hex digits> digest"
    exit 1
  fi

  # Parse the repository, tag and hash from the image URL. The version is the tag after its
  # net, without a -bifrost suffix or the -<digest prefix> of an immutable published tag.
  REPOSITORY=$(echo "$IMAGE" | sed -E 's|^registry.gitlab.com/([^:@]*)[:@].*|\1|')
  TAG=$(echo "$IMAGE" | sed -E 's|^[^@]*:([^:@]*)@.*|\1|')
  HASH=$(echo "$IMAGE" | sed -E 's|.*@sha256:([^@]*)|\1|')
  VERSION=$(echo "$TAG" | sed -E 's/-[0-9a-f]{12}$//; s/-bifrost$//; s/^(mainnet|stagenet|chainnet)-//')

  AUTH=$TOKEN
  case $REPOSITORY in
    thorchain/thornode) ;;
    thorchain/thornode-release-pull*)
      AUTH=$(private_registry_token "$REPOSITORY")
      STATUS=none
      [ -z "$AUTH" ] || STATUS=$(manifest_status "$REPOSITORY" "$TAG" "$AUTH")
      case $STATUS in
        200) ;;
        404)
          echo "Error: $IMAGE"
          echo "$REPOSITORY has no tag $TAG"
          exit 1
          ;;
        *)
          echo "Warning: $IMAGE"
          printf '%sNot checked: CI cannot read this private release image (%s; add node-launcher to the job token allowlist of %s)%s\n' "$RED" "$STATUS" "$REPOSITORY" "$RESET"
          echo
          HAS_WARNINGS=1
          return
          ;;
      esac
      # The version check below runs the image.
      if ! echo "$CI_JOB_TOKEN" | docker login -u gitlab-ci-token --password-stdin registry.gitlab.com >/dev/null; then
        echo "Warning: $IMAGE"
        printf '%sNot checked: docker login with the job token failed%s\n' "$RED" "$RESET"
        echo
        HAS_WARNINGS=1
        return
      fi
      ;;
    *)
      echo "Error: $IMAGE is not a thornode or release-pull image"
      exit 1
      ;;
  esac

  # verify the tag matches the digest
  DIGEST=$(gitlab_registry_digest "$REPOSITORY" "$TAG" "$AUTH")
  if [ "sha256:$HASH" != "$DIGEST" ]; then
    echo "Error: $IMAGE"
    echo "Digest mismatch: $HASH != $DIGEST"
    exit 1
  fi

  IMAGE_VERSION_LONG=$(docker run --rm "$IMAGE" thornode version --long)

  IMAGE_VERSION=$(echo "$IMAGE_VERSION_LONG" | yq -r '.version')
  if [ "$IMAGE_VERSION" != "$VERSION" ]; then
    echo "Error: $IMAGE"
    echo "Version mismatch: $IMAGE_VERSION != $VERSION"
    exit 1
  fi

  IMAGE_NETWORK=$(echo "$IMAGE_VERSION_LONG" | yq -r '.build_tags')
  if [ "$IMAGE_NETWORK" != "$EXPECTED_NETWORK" ]; then
    echo "Error: $IMAGE"
    echo "Network mismatch: $IMAGE_NETWORK != $EXPECTED_NETWORK"
    exit 1
  fi

  IMAGE_COMMIT=$(echo "$IMAGE_VERSION_LONG" | yq -r '.commit')
  if [ "$IMAGE_NETWORK" = "mainnet" ]; then
    # check that the tag explicitly matches the image commit
    TAG_COMMIT=$(curl -fs "https://gitlab.com/api/v4/projects/13422983/repository/commits/v$VERSION" | jq -r '.id // empty')
    REPO_COMMIT=${TAG_COMMIT:-"unavailable (tag not found or lookup failed)"}
    if [ "$IMAGE_COMMIT" != "$REPO_COMMIT" ]; then
      # a release built from a private patch has a commit that is not in the
      # public repo at all - report that separately from the tag pointing at a
      # different commit, which is a genuine mismatch
      for ATTEMPT in $(seq 1 10); do
        COMMIT_CODE=$(curl -s --connect-timeout 10 --max-time 30 -o /dev/null -w '%{http_code}' "https://gitlab.com/api/v4/projects/13422983/repository/commits/$IMAGE_COMMIT") || COMMIT_CODE=000
        if [ "$COMMIT_CODE" = 200 ] || [ "$COMMIT_CODE" = 404 ]; then
          break
        fi
        if [ "$ATTEMPT" -lt 10 ]; then
          echo "retrying commit $IMAGE_COMMIT (HTTP $COMMIT_CODE)..." >&2
          sleep 5
        fi
      done
      echo "Warning: $IMAGE"
      echo "Image Commit: $IMAGE_COMMIT"
      if [ "$COMMIT_CODE" = "404" ]; then
        printf '%sCould not fetch image commit from repo (commit may be from a private patch), tag v%s is %s%s\n' "$RED" "$VERSION" "$REPO_COMMIT" "$RESET"
      elif [ "$COMMIT_CODE" = "200" ] && [ -z "$TAG_COMMIT" ]; then
        # the image commit is public, only the tag lookup failed - not a mismatch
        printf '%sCould not fetch tag v%s from repo, image commit is in the public repo%s\n' "$RED" "$VERSION" "$RESET"
      elif [ "$COMMIT_CODE" = "200" ]; then
        printf '%sCommit mismatch: image=%s tag=%s%s\n' "$RED" "$IMAGE_COMMIT" "$REPO_COMMIT" "$RESET"
      else
        printf '%sCould not verify image commit from repo (HTTP %s after 10 attempts), tag v%s is %s%s\n' "$RED" "$COMMIT_CODE" "$VERSION" "$REPO_COMMIT" "$RESET"
      fi
      echo
      HAS_WARNINGS=1
    fi
  else
    # check that the version on the repo commit matches
    REPO_URL="https://gitlab.com/thorchain/thornode/-/raw/$IMAGE_COMMIT/version"
    REPO_VERSION=$(curl -s -w '\n%{http_code}' "$REPO_URL")
    HTTP_CODE=$(echo "$REPO_VERSION" | tail -1)
    REPO_VERSION=$(echo "$REPO_VERSION" | sed '$d')
    if [ "$HTTP_CODE" != "200" ]; then
      echo "Warning: $IMAGE"
      echo "Image Commit: $IMAGE_COMMIT"
      printf '%sCould not fetch version from repo (commit may be from a private patch)%s\n' "$RED" "$RESET"
      echo
      HAS_WARNINGS=1
    elif [ "$IMAGE_VERSION" != "$REPO_VERSION" ]; then
      echo "Error: $IMAGE"
      echo "Image Commit: $IMAGE_COMMIT"
      echo "Image Version: $IMAGE_VERSION"
      echo "Repo Version: $REPO_VERSION"
      exit 1
    fi
  fi

  echo "Image $IMAGE is valid"
  echo "$IMAGE_VERSION_LONG" | head -n5
  echo
}

# check <values-file> <network>
check() {
  VALUES_FILE="$1"
  EXPECTED_NETWORK="$2"

  echo "Checking thornode $EXPECTED_NETWORK..."

  # Get the number of versions, only check the last 2
  VERSION_COUNT=$(yq -r '.thornode.versions | length' "$VALUES_FILE")
  START=$((VERSION_COUNT - 2))
  if [ "$START" -lt 0 ]; then
    START=0
  fi

  for i in $(seq "$START" $((VERSION_COUNT - 1))); do
    echo "Checking version $i (height: $(yq -r ".thornode.versions[$i].height" "$VALUES_FILE" || true))"

    # Check the main image
    MAIN_IMAGE=$(yq -r ".thornode.versions[$i].image" "$VALUES_FILE")
    echo "Checking main image: $MAIN_IMAGE"
    check_image "$MAIN_IMAGE" "$EXPECTED_NETWORK"

    # Check if there are container-specific images
    if [ "$(yq -r ".thornode.versions[$i].containers // \"null\"" "$VALUES_FILE" || true)" != "null" ]; then
      # Get all container keys
      CONTAINER_KEYS=$(yq -r ".thornode.versions[$i].containers | keys | .[]" "$VALUES_FILE")

      # Check each container image
      for container_key in $CONTAINER_KEYS; do
        CONTAINER_IMAGE=$(yq -r ".thornode.versions[$i].containers[\"$container_key\"]" "$VALUES_FILE")
        echo "Checking container '$container_key' image: $CONTAINER_IMAGE"
        check_image "$CONTAINER_IMAGE" "$EXPECTED_NETWORK"
      done
    fi
  done
}

check thornode-stack/mainnet.yaml mainnet
check thornode-stack/stagenet.yaml stagenet

# NOTE: disabled for now to avoid build failure.
# check thornode-stack/chainnet.yaml chainnet

if [ "$HAS_WARNINGS" = "1" ]; then
  printf '%sExiting with warnings.%s\n' "$RED" "$RESET"
  exit 77
fi
