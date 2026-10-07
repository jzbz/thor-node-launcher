########################################################################################
# Build
########################################################################################

# Gaia v28.1.1 is the public release of the gaia build the Cosmos Hub validator set ran
# from halt-height 32830000 until the v28.2.0 software upgrade (33073000), unpublished at the
# time as "v28.1.0" (CosmWasm code upload and contract instantiation disabled). It replaces the
# reverse-engineered gaia-daemon-28.0.0-wasmhotfix2 image for that range of the version map.
# The release ships a static linux/amd64 binary signed with the Gaia release key
# (https://github.com/cosmos/security/tree/main/release/gaia/signing). We pin the archive
# checksum and verify the detached signature against the vendored public key.
#
# The 28.2.0 and 28.3.0 security builds were only published to
# https://hub-security-binary-distribution.s3.us-east-2.amazonaws.com/v${VERSION}; public
# releases are on GitHub. Point BASE_URL at the S3 bucket for a security-track release.

FROM alpine:3.22 AS build

RUN apk add --no-cache curl file gnupg

WORKDIR /work
COPY version /version
COPY cosmos-release.asc /work/cosmos-release.asc

# Gaia release signing key: Cosmos-Release <nodes@cosmoslabs.io>
ARG RELEASE_SIGNING_FINGERPRINT=E6259F169C7B913DBB75DE025395305D29B88B32
# Verified with gpgv against a dearmored keyring (no keybox/agent state between layers).
RUN gpg --batch --show-keys --with-colons cosmos-release.asc > keys.txt && \
  [ "$(grep -c '^pub:' keys.txt)" = "1" ] && \
  grep -q "^fpr:::::::::${RELEASE_SIGNING_FINGERPRINT}:$" keys.txt && \
  gpg --batch --dearmor -o cosmos-release.gpg cosmos-release.asc

ARG ARCHIVE_SHA256=991565c4b5273aaf1b5accfbc3d5d9c19e379af072c4f08d74d65166699b4f7d
RUN VERSION="$(sed 's/-.*//' /version)" && \
  BASE_URL="https://github.com/cosmos/gaia/releases/download/v${VERSION}" && \
  curl -fsSL -o gaiad-linux-amd64.tar.gz "${BASE_URL}/gaiad-linux-amd64.tar.gz" && \
  curl -fsSL -o gaiad-linux-amd64.tar.gz.asc "${BASE_URL}/gaiad-linux-amd64.tar.gz.asc" && \
  echo "${ARCHIVE_SHA256}  gaiad-linux-amd64.tar.gz" | sha256sum -c && \
  gpgv --keyring /work/cosmos-release.gpg gaiad-linux-amd64.tar.gz.asc gaiad-linux-amd64.tar.gz && \
  tar xzf gaiad-linux-amd64.tar.gz && \
  sha256sum -c gaiad-linux-amd64/sha256sum.txt && \
  ./gaiad-linux-amd64/gaiad version | grep -x "v${VERSION}"
RUN echo "Ensuring binary is statically linked ..."  \
  && file /work/gaiad-linux-amd64/gaiad | grep -E "static(-pie)? linked"

########################################################################################
# Deploy
########################################################################################

FROM alpine:3.22
RUN apk add --no-cache curl jq
COPY --from=build /work/gaiad-linux-amd64/gaiad /gaiad
COPY entrypoint.sh /entrypoint.sh
COPY app.toml /etc/gaia/app.toml
CMD ["/entrypoint.sh"]
