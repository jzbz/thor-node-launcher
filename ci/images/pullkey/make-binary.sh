#!/bin/sh
# The one way pullkey is built, for the image (Dockerfile) and for the checks: the Go version
# from go.mod and fixed flags make the same source give the same binary, whose sha256 is in
# pullkey.sha256. scripts/check-pullkey-image.sh and ci/images/build.sh compare the published
# image with it. Usage: make-binary.sh [--native] <output path>
# --native builds for this machine instead of linux/amd64 (to run pullkey seal locally).
set -eu
target="GOOS=linux GOARCH=amd64"
if [ "$1" = --native ]; then
  target=
  shift
fi
out=$1
# A relative path is the caller's, not this directory's.
case $out in
  /*) ;;
  *) out=$PWD/$out ;;
esac
cd "$(dirname "$0")"
version=$(sed -n 's/^go //p' go.mod)
# shellcheck disable=SC2086 # $target is empty or two assignments
env CGO_ENABLED=0 $target GOFLAGS=-mod=readonly GOTOOLCHAIN="go$version" \
  go build -trimpath -buildvcs=false -ldflags='-s -w -buildid=' -o "$out" .
