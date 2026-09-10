########################################################################################
# Build
########################################################################################

# Source: https://github.com/cosmos/gaia/blob/main/Dockerfile

FROM golang:1.25-alpine AS build

WORKDIR /app
COPY version /version

ENV PACKAGES="curl build-base git bash file linux-headers eudev-dev"
RUN apk add --no-cache $PACKAGES

ARG SRC_COMMIT=a2b06c8d088df47bd32efe9d09b10a8ce48edd1f
RUN VERSION="$(sed 's/-.*//' /version)" && \
  git init && \
  git remote add origin https://github.com/cosmos/gaia && \
  git fetch --depth 1 origin "v${VERSION}" && \
  git checkout $SRC_COMMIT

# Hotfix: mirror the unpublished gaia v28.1.0 the Cosmos Hub validator set runs since
# height 32878318 (MsgStoreCode, MsgInstantiateContract{,2}, MsgStoreAndInstantiateContract and
# MsgStoreAndMigrateContract rejected in the ante handler and in the wasm msg server). See ci/images/gaia-daemon/patches/README.md.
COPY patches /app/patches
RUN git apply --check /app/patches/gaia-v28.0.0-disable-wasm-msgs.patch && \
  git apply /app/patches/gaia-v28.0.0-disable-wasm-msgs.patch
# wasmd is patched through a local module replace; the tag must match go.mod.
ARG WASMD_VERSION=v0.60.8
RUN grep -qE "github.com/CosmWasm/wasmd ${WASMD_VERSION}$" go.mod && \
  git clone --depth 1 -b "${WASMD_VERSION}" https://github.com/CosmWasm/wasmd /app/wasmd && \
  git -C /app/wasmd apply --check /app/patches/wasmd-${WASMD_VERSION}-disable-wasm-msgs.patch && \
  git -C /app/wasmd apply /app/patches/wasmd-${WASMD_VERSION}-disable-wasm-msgs.patch && \
  go mod edit -replace github.com/CosmWasm/wasmd=/app/wasmd && go mod tidy

# See https://github.com/CosmWasm/wasmvm/releases
ARG WASMVM_VERSION=v2.3.4
ADD https://github.com/CosmWasm/wasmvm/releases/download/${WASMVM_VERSION}/libwasmvm_muslc.aarch64.a /lib/libwasmvm_muslc.aarch64.a
ADD https://github.com/CosmWasm/wasmvm/releases/download/${WASMVM_VERSION}/libwasmvm_muslc.x86_64.a /lib/libwasmvm_muslc.x86_64.a
RUN sha256sum /lib/libwasmvm_muslc.aarch64.a | grep 9a88d39e59e38f7819e3c0d849d09c4cd0b62e40d61ede8564f84a2accbe7c3b
RUN sha256sum /lib/libwasmvm_muslc.x86_64.a | grep fb9760c06da3871566df4daed7472e5e0856f4f3c7221728bb976818ee1b6128
RUN cp "/lib/libwasmvm_muslc.$(uname -m).a" /lib/libwasmvm_muslc.a

# build
RUN go mod download
# the flag -D__BLST_PORTABLE__ is added to support mocknet usage on MacOS
RUN LEDGER_ENABLED=false LINK_STATICALLY=true BUILD_TAGS=muslc CGO_CFLAGS="-O -D__BLST_PORTABLE__" make build
RUN echo "Ensuring binary is statically linked ..."  \
  && file /app/build/gaiad | grep "statically linked"

########################################################################################
# Deploy
########################################################################################

FROM alpine:3.22
RUN apk add --no-cache curl jq
COPY --from=build /app/build/gaiad /gaiad
COPY entrypoint.sh /entrypoint.sh
COPY app.toml /etc/gaia/app.toml
CMD ["/entrypoint.sh"]
