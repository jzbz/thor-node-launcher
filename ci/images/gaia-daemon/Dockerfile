########################################################################################
# Build
########################################################################################

# Gaia v29.1.0 is the binary for the v29.1.0 software upgrade (Cosmos Hub proposal 1061,
# height 33935300, ~2026-11-18 12:40 UTC): state-breaking fix for legacy ParameterChangeProposal
# decoding plus wasmd 0.60.10 / wasmvm 2.3.6. Like v29.0.1 the release ships the static
# linux/amd64 binary directly (gaiad-v${VERSION}-linux-amd64, no tarball), signed with the Gaia
# release key (https://github.com/cosmos/security/tree/main/release/gaia/signing). We pin the
# binary checksum (= the linux/amd64 checksum in the on-chain upgrade plan) and verify the
# detached signature against the vendored public key.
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

ARG BINARY_SHA256=bba80bdeeede77af5f32e545080ee4e94988b4ffb2820fb7b28a8fd45eb15a44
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
