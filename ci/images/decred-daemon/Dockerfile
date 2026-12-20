FROM golang:1.24-bookworm AS builder

COPY version /version
WORKDIR /src

RUN apt-get update && \
  apt-get -y install --no-install-recommends ca-certificates git && \
  rm -rf /var/lib/apt/lists/*

RUN VERSION="$(tr -d '[:space:]' < /version)" && \
  git clone --depth 1 --branch "release-v${VERSION}" https://github.com/decred/dcrd.git /src/dcrd && \
  cd /src/dcrd && \
  CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /usr/local/bin/dcrd . && \
  CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /usr/local/bin/dcrctl ./cmd/dcrctl

FROM debian:12-slim

COPY --from=builder /usr/local/bin/dcrd /usr/local/bin/dcrd
COPY --from=builder /usr/local/bin/dcrctl /usr/local/bin/dcrctl

RUN apt-get update && \
  apt-get -y install --no-install-recommends \
    ca-certificates \
    curl \
    jq \
    openssl && \
  rm -rf /var/lib/apt/lists/*

COPY ./scripts /scripts
RUN chmod +x /scripts/entrypoint.sh /scripts/probe.sh

RUN useradd --create-home --shell /bin/bash decred
USER decred

EXPOSE 9108 9109 19108 19109 19561 19565
VOLUME ["/home/decred/.dcrd"]

ENTRYPOINT ["/scripts/entrypoint.sh"]
CMD ["dcrd"]
