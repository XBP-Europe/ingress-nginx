#!/usr/bin/env bash
# Load images into a kind cluster, each for the Docker host's platform only.
#
#   distribution/smoke/kind-load.sh KIND CLUSTER [--nodes NODE[,NODE...]] IMAGE...
#
# `kind load docker-image` saves the whole image. With Docker's containerd image store (the default of Docker 29,
# on the ubuntu-26.04 runners) an image pulled for one platform keeps its multi-platform index while only that
# platform's content is there, and the nodes' `ctr images import --all-platforms` then fails ("content digest ...
# not found"). `docker save --platform` (Docker 28+) writes the host's platform alone, which kind loads as an
# archive; with the classic image store (Docker 28 on the ubuntu-24.04 runners) the result is the same image.
set -euo pipefail
die() { echo "kind-load: $*" >&2; exit 1; }
[ $# -ge 3 ] || die "usage: kind-load.sh KIND CLUSTER [--nodes NODE[,NODE...]] IMAGE..."
KIND="$1" CLUSTER="$2"; shift 2
NODES=()
if [ "${1:-}" = --nodes ]; then NODES=(--nodes "${2:?--nodes needs a value}"); shift 2; fi
[ $# -ge 1 ] || die "no image"
platform="$(docker version -f '{{.Server.Os}}/{{.Server.Arch}}')" || die "cannot ask Docker for its platform"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
for image in "$@"; do
  if ! docker save --platform "$platform" "$image" -o "$T/image.tar"; then
    # what Docker holds for it: the platforms of its index and whether their content is there
    { docker info -f 'Docker {{.ServerVersion}}, storage {{.Driver}}' && docker image ls --tree "$image" &&
      docker image inspect -f '{{.Id}} {{.Os}}/{{.Architecture}}{{with .Variant}}/{{.}}{{end}} {{.RepoDigests}}' "$image"; } >&2 || true
    die "cannot save $image for $platform"
  fi
  "$KIND" load image-archive --name "$CLUSTER" "${NODES[@]}" "$T/image.tar" || die "cannot load $image"
  rm -f "$T/image.tar"
done
