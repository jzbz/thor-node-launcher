########################################################################################
# Build
########################################################################################

# Gaia v29.2.1 publishes the source of the security fixes in the binary-only v29.2.0 release
# (emergency coordinated restart at halt-height 34125530 on 2026-12-01): CometBFT v0.38.27,
# Cosmos SDK v0.53.9, wasmd v0.60.11 and wasmvm v2.3.7. It is a drop-in replacement for v29.2.0
# with no halt height and no governance upgrade. Like v29.2.0 the release ships the static
# linux/amd64 binary directly (gaiad-v${VERSION}-linux-amd64, no tarball), signed with the Gaia
# release key (https://github.com/cosmos/security/tree/main/release/gaia/signing). We pin the
# binary checksum and verify the detached signature against the vendored public key.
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

ARG BINARY_SHA256=ba91427613508982fd1360b83f35192f68c9656669a5c1693ee5a540bba8a461
RUN VERSION="$(sed 's/-.*//' /version)" && \
  BASE_URL="https://github.com/cosmos/gaia/releases/download/v${VERSION}" && \
  BIN="gaiad-v${VERSION}-linux-amd64" && \
  curl -fsSL -o "${BIN}" "${BASE_URL}/${BIN}" && \
  curl -fsSL -o "${BIN}.asc" "${BASE_URL}/${BIN}.asc" && \
  echo "${BINARY_SHA256}  ${BIN}" | sha256sum -c && \
  gpgv --keyring /work/cosmos-release.gpg "${BIN}.asc" "${BIN}" && \
  mkdir gaiad-linux-amd64 && \
  install -m 0755 "${BIN}" gaiad-linux-amd64/gaiad && \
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
