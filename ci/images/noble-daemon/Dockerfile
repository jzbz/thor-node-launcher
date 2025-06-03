########################################################################################
# Build
########################################################################################

# Source: https://github.com/cosmos/gaia/blob/main/Dockerfile

FROM golang:1.22-alpine AS build

WORKDIR /app
COPY version /version

ENV PACKAGES="curl build-base git bash file linux-headers eudev-dev"
RUN apk add --no-cache $PACKAGES

ARG SRC_COMMIT=1bed9aae699c29add45301b2e6696ebcf2cf3f57
RUN VERSION="$(sed 's/-.*//' /version)" && \
  git init && \
  git remote add origin https://github.com/noble-assets/noble && \
  git fetch --depth 1 origin "v${VERSION}" && \
  git checkout $SRC_COMMIT

# build
RUN go mod download
RUN LEDGER_ENABLED=false make build

########################################################################################
# Deploy
########################################################################################

FROM alpine:3.21
RUN apk add --no-cache curl jq
COPY --from=build /app/build/nobled /nobled
COPY entrypoint.sh /entrypoint.sh
COPY app.toml /etc/noble/app.toml
CMD ["/entrypoint.sh"]
