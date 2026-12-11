#!/usr/bin/env bash
# Docker Hub through Google's mirror on a GitHub-hosted runner (every job that pulls a Docker Hub image runs
# this first): the Docker daemon pulls docker.io images from mirror.gcr.io, Google's read-only cache of Docker
# Hub, and from Docker Hub only when the mirror fails. The mirror needs no Docker Hub token, so neither Docker
# Hub's rate limit on anonymous pulls nor an outage of its authentication service (which stopped a release
# build) stops a job. Every Docker Hub image we use is pinned by digest, and a pull by digest verifies it, so
# the mirror's copy is the same image.
#
# What does not pull through the daemon reads DOCKER_HUB_MIRROR, which this sets for the job's later steps
# ($GITHUB_ENV): the build's platform probe (docker buildx imagetools, build-ingress-nginx.sh) and containerd in
# the e2e suite's kind cluster (e2e/run-e2e.sh). Trivy comes from ghcr.io, where Aqua's signature is too.
#
#   distribution/ci/docker-hub-mirror.sh     on a GitHub-hosted runner (sudo, systemd); restarts the daemon
#
# Exit 0 when the daemon runs with the mirror, 1 otherwise.
set -euo pipefail
die() { echo "ERROR: $*" >&2; exit 1; }
MIRROR=mirror.gcr.io
command -v jq >/dev/null || die "missing tool: jq"
cfg=/etc/docker/daemon.json
cur='{}'
if sudo test -s "$cfg"; then cur="$(sudo cat "$cfg")"; fi
# the runner's own settings stay; the mirror goes first
new="$(jq --arg m "https://$MIRROR" '.["registry-mirrors"] = ([$m] + ((.["registry-mirrors"] // []) - [$m]))' <<<"$cur")" ||
  die "$cfg is not JSON"
printf '%s\n' "$new" | sudo tee "$cfg" >/dev/null
sudo systemctl restart docker || die "the Docker daemon did not restart"
for _ in $(seq 1 60); do docker info >/dev/null 2>&1 && break; sleep 1; done
docker info --format '{{json .RegistryConfig.Mirrors}}' 2>/dev/null |
  jq -e --arg m "https://$MIRROR" 'any(.[]?; rtrimstr("/") == $m)' >/dev/null ||
  die "the Docker daemon does not list $MIRROR as a registry mirror"
[ -z "${GITHUB_ENV:-}" ] || echo "DOCKER_HUB_MIRROR=$MIRROR" >> "$GITHUB_ENV"
echo "Docker Hub images through $MIRROR (from Docker Hub when the mirror fails)"
