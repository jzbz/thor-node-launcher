########################################################################################
# Build
########################################################################################

# Gaia v29.2.0 is the binary for the v29.2.0 software upgrade (Cosmos Hub proposal 1062,
# height 34181000, ~2026-12-04 13:30 UTC): state-breaking ML-DSA-65 support in IBC 07-tendermint
# counterparty headers, CometBFT 0.38.26, Go 1.26.11. Like v29.1.0 the release ships the static
# linux/amd64 binary directly (gaiad-v${VERSION}-linux-amd64, no tarball), signed with the Gaia
# release key (https://github.com/cosmos/security/tree/main/release/gaia/signing). We pin the
# binary checksum and verify the detached signature against the vendored public key (the
# proposal's upgrade plan carries no binaries, so the checksum comes from the release).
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

ARG BINARY_SHA256=0ea4213c8aa73e541f533671ca75d7e41d957ccbc59e81eaee39b3ade8f4caaf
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
