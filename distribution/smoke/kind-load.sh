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
#
# The containerd image store also skips downloading a layer whose unpacked snapshot is already there from another
# image (nginx:1.30-alpine's Alpine 3.24.4 layer after one of our Alpine 3.24.4 builds was loaded): the image runs,
# but its compressed layer is not in the store and `docker save` fails ("... was found but does not provide the
# specified platform"). Then an image pulled from a registry (one with a repository digest) is pulled by each node
# itself, by that digest, so it is the same image (Docker Hub's through DOCKER_HUB_MIRROR when set,
# distribution/ci/docker-hub-mirror.sh), and tagged with the name the pods use; any other image cannot be loaded.
set -euo pipefail
die() { echo "kind-load: $*" >&2; exit 1; }
[ $# -ge 3 ] || die "usage: kind-load.sh KIND CLUSTER [--nodes NODE[,NODE...]] IMAGE..."
KIND="$1" CLUSTER="$2"; shift 2
NODES=()
if [ "${1:-}" = --nodes ]; then NODES=(--nodes "${2:?--nodes needs a value}"); shift 2; fi
[ $# -ge 1 ] || die "no image"
platform="$(docker version -f '{{.Server.Os}}/{{.Server.Arch}}')" || die "cannot ask Docker for its platform"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT

# a reference's full form, as containerd names images: nginx:1.30-alpine -> docker.io/library/nginx:1.30-alpine
full() {
  local first="${1%%/*}"
  if [[ "$1" != */* ]]; then echo "docker.io/library/$1"
  elif [[ "$first" != *.* && "$first" != *:* && "$first" != localhost ]]; then echo "docker.io/$1"
  else echo "$1"; fi
}

# the nodes pull IMAGE by the repository digest Docker has for it; 1 when it has none (a local image)
pull_in_nodes() {
  local image="$1" repo digest src want node nodes
  repo="${image%@*}"; [[ "${repo##*/}" != *:* ]] || repo="${repo%:*}"   # without its digest or tag
  digest="$(docker image inspect -f '{{range .RepoDigests}}{{println .}}{{end}}' "$image" |
    awk -v p="$repo@" 'index($0, p) == 1 {print substr($0, length(p) + 1); exit}')"
  [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
  src="$(full "$repo")@$digest"; want="$(full "$image")"
  if [ "${src%%/*}" = docker.io ] && [ -n "${DOCKER_HUB_MIRROR:-}" ]; then
    src="$DOCKER_HUB_MIRROR/${src#docker.io/}"
  fi
  if [ ${#NODES[@]} -gt 0 ]; then nodes="${NODES[1]//,/ }"; else nodes="$("$KIND" get nodes --name "$CLUSTER")"; fi
  for node in $nodes; do
    docker exec "$node" ctr -n k8s.io images pull --platform "$platform" "$src" >/dev/null || return 2
    [ "$src" = "$want" ] || docker exec "$node" ctr -n k8s.io images tag --force "$src" "$want" >/dev/null || return 2
  done
  echo "kind-load: $image pulled by the nodes as $src" >&2
}

for image in "$@"; do
  if docker save --platform "$platform" "$image" -o "$T/image.tar" 2> "$T/err"; then
    "$KIND" load image-archive --name "$CLUSTER" "${NODES[@]}" "$T/image.tar" || die "cannot load $image"
    rm -f "$T/image.tar"
    continue
  fi
  rc=0; pull_in_nodes "$image" || rc=$?
  [ "$rc" != 0 ] || continue
  cat "$T/err" >&2
  # what Docker holds for it: the platforms of its index and whether their content is there
  { docker info -f 'Docker {{.ServerVersion}}, storage {{.Driver}}' && docker image ls --tree "$image" &&
    docker image inspect -f '{{.Id}} {{.Os}}/{{.Architecture}} {{.RepoDigests}}' "$image"; } >&2 || true
  if [ "$rc" = 1 ]; then die "cannot save $image for $platform"; fi
  die "cannot save $image for $platform, and the nodes could not pull it"
done
