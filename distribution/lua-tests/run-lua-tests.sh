#!/usr/bin/env bash
# The repository's Lua unit tests (rootfs/etc/nginx/lua/test: busted under resty, ~190 cases for balancer,
# configuration, certificate, monitor, ...) of one commit: xbp patch 0008 changes configuration.lua and brings
# two cases of its own, and the Go tests do not cover Lua. Runs `make lua-test` (test/test-lua.sh in the
# e2e-test-runner image pinned by digest in build/run-in-docker.sh) in a staged copy of the commit
# (git archive), so the working tree stays as it is, and with HOME an empty directory: run-in-docker.sh
# mounts $HOME/.kube into the container, and the tests need no kubeconfig.
#
#   distribution/lua-tests/run-lua-tests.sh [--commit REV]
#   --commit REV     the commit to test, any git revision                                   [HEAD]
#                    (--commit controller-v1.15.18: the base release's own cases, without our changes)
#
# Limits: the runner's OpenResty, not this repository's nginx with OpenResty's modules (those load the same
# Lua files in the build's checks, the smoke test and the e2e suite).
# Exit: make's exit code. Log and summary: distribution/lua-tests/work/g<commit>-<time>/.
{  # parsed as a whole before it runs: bash reads a script while executing it, and editing a running
   # script made it execute shifted code
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(git -C "$HERE" rev-parse --show-toplevel)"
# Cleanup of the root-owned files run-in-docker.sh leaves in the staged copy.
ALPINE=alpine:3.24.4@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf
COMMIT_REV=HEAD
usage() { sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
while [ $# -gt 0 ]; do
  case "$1" in
    --commit) COMMIT_REV="$2"; shift 2 ;;
    -h|--help) usage ;;
    *) echo "unknown argument $1" >&2; usage ;;
  esac
done
COMMIT="$(git -C "$REPO" rev-parse -q --verify "$COMMIT_REV^{commit}")" || { echo "--commit $COMMIT_REV is no commit of $REPO" >&2; exit 2; }
SHORT="${COMMIT:0:8}"

OUT="$HERE/work/g$SHORT-$(date +%Y%m%dT%H%M%S)"
CP="$OUT/src"
mkdir -p "$CP" "$OUT/empty-home/.kube"
cleanup() {
  # run-in-docker.sh runs as root and may leave root-owned files in the copy
  docker run --rm -v "$OUT:/o" "$ALPINE" sh -c 'rm -rf /o/src /o/empty-home' >/dev/null 2>&1 || true
  rm -rf "$CP" "${OUT:?}/empty-home" 2>/dev/null || true
}
trap cleanup EXIT
git -C "$REPO" archive "$COMMIT" | tar -x -C "$CP"
echo "==> Lua unit tests: commit $COMMIT ($COMMIT_REV); output $OUT"

case "$(uname -m)" in x86_64) arch=amd64 ;; aarch64) arch=arm64 ;; *) arch="$(uname -m)" ;; esac
set +e
docker_config="${DOCKER_CONFIG:-$HOME/.docker}"
DOCKER_CONFIG="$docker_config" HOME="$OUT/empty-home" ARCH="$arch" make -C "$CP" lua-test > "$OUT/test.log" 2>&1
rc=$?
set -e
{
  echo "commit=$COMMIT ref=$COMMIT_REV exit=$rc"
  # busted (in colour, the runner has a tty): "192 successes / 0 failures / 0 errors / 0 pending : 0.2 seconds"
  sed 's/\x1b\[[0-9;]*m//g; s/\r$//' "$OUT/test.log" > "$OUT/test.txt"
  grep -aE '[0-9]+ successes? / [0-9]+ failures? / [0-9]+ errors?' "$OUT/test.txt" | tail -1 || true
  grep -aE '^(Failure|Error) (->|→)' "$OUT/test.txt" | head -20 || true
} | tee "$OUT/summary.txt"
[ "$rc" = 0 ] || tail -30 "$OUT/test.txt"
exit "$rc"
}
