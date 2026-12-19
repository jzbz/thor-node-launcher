# Upstream: https://github.com/ava-labs/avalanchego/blob/v1.15.4/Dockerfile

# Changes to the minimum golang version must also be replicated in
# scripts/ansible/roles/golang_base/defaults/main.yml
# scripts/build_avalanche.sh
# scripts/local.Dockerfile
# Dockerfile (here)
# README.md
# go.mod
# ============= Compilation Stage ================
# Pinned to go.mod's 1.26.10. Since v1.15.4 avalanchego uses firewood-go v0.9.1, whose
# static library no longer carries the LLVM LTO section that Go 1.26.11 rejected
# (ava-labs/avalanchego#6414).
FROM golang:1.26.10-bookworm AS builder

COPY version /version
ARG COMMIT=bcbf7be7a1f63cae85954a6e8ede1c52b2a8dfbb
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
