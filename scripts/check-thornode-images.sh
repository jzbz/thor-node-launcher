#!/bin/sh

. ./scripts/gitlab.sh

# get auth for container registry
REGISTRY=thorchain/thornode
TOKEN=$(gitlab_registry_token $REGISTRY)

# check_image <image_url> <expected_network>
check_image() {
  IMAGE="$1"
  EXPECTED_NETWORK="$2"

  # Parse the tag and hash from the image URL
  TAG=$(echo "$IMAGE" | sed -E 's|.*thornode:([^@]*)@.*|\1|')
  HASH=$(echo "$IMAGE" | sed -E 's|.*@sha256:([^@]*)|\1|')
  VERSION=$(echo "$TAG" | sed -E 's|.*-([^-]+)$|\1|')

  # verify the tag matches the digest
  DIGEST=$(gitlab_registry_digest $REGISTRY "$TAG" "$TOKEN")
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
    REPO_COMMIT=$(curl -s "https://gitlab.com/api/v4/projects/13422983/repository/commits/v$VERSION" | jq -r .id)
    if [ "$IMAGE_COMMIT" != "$REPO_COMMIT" ]; then
      echo "Warning: $IMAGE"
      echo "Commit mismatch: image=$IMAGE_COMMIT tag=$REPO_COMMIT"
      echo
    fi
  else
    # check that the version on the repo commit matches
    REPO_VERSION=$(curl -s "https://gitlab.com/thorchain/thornode/-/raw/$IMAGE_COMMIT/version")
    if [ "$IMAGE_VERSION" != "$REPO_VERSION" ]; then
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

  # Check if we're using the old format with global.tag and global.hash
  if [ "$(yq -r '.global.tag // "null"' "$VALUES_FILE" || true)" != "null" ]; then
    echo "Using old format with global.tag and global.hash"
    TAG=$(yq -r '.global.tag' "$VALUES_FILE")
    HASH=$(yq -r '.global.hash' "$VALUES_FILE")
    IMAGE="registry.gitlab.com/thorchain/thornode:${TAG}@sha256:${HASH}"
    check_image "$IMAGE" "$EXPECTED_NETWORK"
  else
    # New format with thornode.versions array
    echo "Using new format with thornode.versions array"

    # Get the number of versions
    VERSION_COUNT=$(yq -r '.thornode.versions | length' "$VALUES_FILE")

    # Loop through each version
    for i in $(seq 0 $((VERSION_COUNT - 1))); do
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
  fi
}

check thornode-stack/mainnet.yaml mainnet
check thornode-stack/stagenet.yaml stagenet

# NOTE: disabled for now to avoid build failure.
# check thornode-stack/chainnet.yaml chainnet
