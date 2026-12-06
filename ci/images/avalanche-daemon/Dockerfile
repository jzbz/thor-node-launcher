# Upstream: https://github.com/ava-labs/avalanchego/blob/v1.15.3/Dockerfile

# Changes to the minimum golang version must also be replicated in
# scripts/ansible/roles/golang_base/defaults/main.yml
# scripts/build_avalanche.sh
# scripts/local.Dockerfile
# Dockerfile (here)
# README.md
# go.mod
# ============= Compilation Stage ================
# Pinned to go.mod's 1.26.10: Go 1.26.11 rejects the LLVM LTO section in
# firewood-go v0.9.0's static library (fixed upstream after v1.15.3 by
# ava-labs/avalanchego#6414, firewood-go v0.9.1).
FROM golang:1.26.10-bookworm AS builder

COPY version /version
ARG COMMIT=983815fd993acf846a27749b598f0fea4d876a75
WORKDIR /build
RUN TAG="v$(sed 's/-.*//' /version)" && \
  git init && \
  git remote add origin https://github.com/ava-labs/avalanchego && \
  git fetch --depth 1 origin "$TAG" && \
  git checkout $COMMIT && \
  ./scripts/build.sh

# ============= Cleanup Stage ================
FROM debian:12-slim AS execution

# Install curl and jq for startup and liveness probes
RUN apt-get update && apt-get install -y curl jq

# Maintain compatibility with previous images
RUN mkdir -p /avalanchego/build
WORKDIR /avalanchego/build

# Copy the executables into the container
COPY --from=builder /build/build/ .

CMD [ "./avalanchego" ]
