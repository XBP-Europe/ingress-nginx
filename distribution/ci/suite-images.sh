#!/usr/bin/env bash
# The images a job of suites.yml tests, as local names in DIR/images.txt (controller, then base), from the
# artifact the job downloaded into DIR:
#
#   distribution/ci/suite-images.sh artifact DIR   the nightly's: DIR/images.tar.zst (docker save of the build's
#                                                  amd64 images, build-verify.yml) and its DIR/images.txt
#   distribution/ci/suite-images.sh staged DIR     a release's: the amd64 images of the staged record
#                                                  DIR/staged.json, pulled from ghcr.io by digest
#                                                  (distribution/release/stage.sh pull; GH_TOKEN: packages: read)
set -euo pipefail
die() { echo "ERROR: $*" >&2; exit 1; }
if [ $# != 2 ] || [ ! -d "$2" ]; then die "usage: suite-images.sh artifact|staged DIR"; fi
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
case "$1" in
  artifact)
    zstd -dc "$2/images.tar.zst" | docker load
    rm "$2/images.tar.zst" ;;
  staged)
    [ -n "${GH_TOKEN:-}" ] || die "GH_TOKEN is not set"
    echo "$GH_TOKEN" | docker login ghcr.io -u "${GITHUB_ACTOR:?}" --password-stdin >/dev/null
    trap 'docker logout ghcr.io >/dev/null' EXIT
    "$HERE/../release/stage.sh" pull "$2/staged.json" controller amd64 localhost/ingress-nginx/controller:staged
    "$HERE/../release/stage.sh" pull "$2/staged.json" base amd64 localhost/ingress-nginx/nginx:staged
    printf '%s\n' localhost/ingress-nginx/controller:staged localhost/ingress-nginx/nginx:staged > "$2/images.txt" ;;
  *) die "usage: suite-images.sh artifact|staged DIR" ;;
esac
cat "$2/images.txt"
