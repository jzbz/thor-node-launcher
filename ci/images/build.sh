#!/bin/sh

set -euo pipefail

REGISTRY="registry.gitlab.com/thorchain/devops/node-launcher"

# login to registry when run on master
if [ "$CI_COMMIT_BRANCH" = "master" ]; then
  docker login -u "${CI_REGISTRY_USER}" -p "${CI_REGISTRY_PASSWORD}" "${CI_REGISTRY}"
fi

# pullkey reads node mnemonics, and its build is reproducible: whatever sits under its tag must
# be exactly the image this source builds (a single linux/amd64 image, one layer, ENTRYPOINT
# /pullkey, the binary ci/images/pullkey/pullkey.sha256 records), including a tag pushed by
# anyone before this master pipeline got to build it.
verify_pullkey() {
  config=$(docker image inspect --format '{{json .Config.Entrypoint}} {{json .Config.Cmd}} {{.Config.User}} {{len .RootFS.Layers}} {{.Os}}/{{.Architecture}}' "$1")
  if [ "$config" != '["/pullkey"] null 65532:65532 1 linux/amd64' ]; then
    echo "$1 is not the pullkey image this source builds: $config"
    exit 1
  fi
  container=$(docker create "$1")
  docker cp "$container:/pullkey" /tmp/pullkey-verify
  docker rm "$container" >/dev/null
  expected=$(cat ci/images/pullkey/pullkey.sha256)
  if ! echo "$expected  /tmp/pullkey-verify" | sha256sum -c -; then
    echo "$1 does not hold the pullkey binary this source builds"
    exit 1
  fi
}

find ci/images/ -name version -printf '%h\n' | xargs basename -a | while read -r image; do
  version=$(cat "ci/images/$image/version")

  # check to see if image version is already published
  if lookup=$(docker manifest inspect "$REGISTRY:${image}-${version}" 2>&1 >/dev/null); then
    echo "Image ${image}:${version} already published."
    if [ "$image" = pullkey ]; then
      # An index would let other platforms carry another image.
      if docker manifest inspect "$REGISTRY:$image-$version" | grep -q '"manifests"'; then
        echo "$REGISTRY:$image-$version is an index, not a single linux/amd64 image"
        exit 1
      fi
      docker pull -q "$REGISTRY:$image-$version"
      verify_pullkey "$REGISTRY:$image-$version"
    fi
  else
    # Nodes pin pullkey by digest, and a rebuild has another one: build it only when the registry
    # says the tag is missing, never on a lookup that failed (network, 5xx, rate limit).
    if [ "$image" = pullkey ] && [ "$CI_COMMIT_BRANCH" = "master" ]; then
      case $lookup in
        *"no such manifest"* | *"manifest unknown"*) ;;
        *)
          echo "Cannot tell whether $REGISTRY:$image-$version is published: $lookup"
          exit 1
          ;;
      esac
    fi
    echo "Building image $image:$version..."
    docker build -t "$REGISTRY:$image-$version" "ci/images/$image"
    if [ "$image" = pullkey ]; then
      verify_pullkey "$REGISTRY:$image-$version"
    fi
    if [ "$CI_COMMIT_BRANCH" = "master" ]; then
      docker push "$REGISTRY:$image-$version"
    fi
  fi

done
