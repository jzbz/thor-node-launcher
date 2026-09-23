########################################################################################
# Build
########################################################################################

# Gaia v28.3.0 is an emergency, non-governance coordinated restart after Cosmos Hub halted
# at height 33086740 (2026-09-22T11:18Z). Like v28.2.0 it is built against private security
# forks of wasmd and wasmvm, so there is no public source tree to build from. The Cosmos Hub
# team distributes a static linux/amd64 binary signed with the Gaia release key
# (https://github.com/cosmos/security/tree/main/release/gaia/signing). We pin the archive
# checksum and verify the detached signature against the vendored public key.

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

ARG ARCHIVE_SHA256=021041ef3e31477e8d10320c855c7fe7aa26ead9739c19e93621738a54dd8f4d
RUN VERSION="$(sed 's/-.*//' /version)" && \
  BASE_URL="https://hub-security-binary-distribution.s3.us-east-2.amazonaws.com/v${VERSION}" && \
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
