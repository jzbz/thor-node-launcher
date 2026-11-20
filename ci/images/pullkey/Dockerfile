########################################################################################
# Build
########################################################################################

# This binary reads node mnemonics: keep the toolchain digest-pinned and the
# dependency set to go.sum (one module, github.com/decred/dcrd/dcrec/secp256k1/v4).
FROM golang:1.27.4-alpine@sha256:0a5f7fe796599ff487605987432e7619ae45beeb2fba4c2ce0b907879932aebf AS build

ENV CGO_ENABLED=0 GOFLAGS=-mod=readonly GOTOOLCHAIN=local
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download && go mod verify
COPY *.go make-binary.sh pullkey.sha256 ./
# The build is reproducible: refuse to ship a binary other than the one pullkey.sha256 records.
RUN go vet ./... && go test -count=1 ./... && ./make-binary.sh /pullkey && \
  echo "$(cat pullkey.sha256)  /pullkey" | sha256sum -c -

########################################################################################
# Deploy
########################################################################################

FROM scratch
COPY --from=build /pullkey /pullkey
USER 65532:65532
ENTRYPOINT ["/pullkey"]
