#!/usr/bin/env bash
# The repository's Go unit tests of one commit: `make test` (test/test.sh: go test of every package but the
# e2e suite, in the e2e-test-runner image pinned by digest in build/run-in-docker.sh, as root, with
# /etc/ingress-controller and envtest's etcd and kube-apiserver), in a staged copy of the commit (git archive),
# so the working tree stays as it is, and with HOME an empty directory: run-in-docker.sh mounts $HOME/.kube
# into the container, and the tests need no kubeconfig. Our controller commits bring cases of their own
# (template, store, controller, tcpproxy, ...).
#
#   distribution/go-tests/run-go-tests.sh [--commit REV]
#   --commit REV     the commit to test, any git revision                                   [HEAD]
#                    (--commit controller-v1.15.19: the base release's own cases, without our changes)
#   GO_TEST_FLAGS='…'  go test flags                    [-race -shuffle=on on amd64, -shuffle=on elsewhere]
#
# Exit: make's exit code. Log and summary: distribution/go-tests/work/g<commit>-<time>/.
{  # parsed as a whole before it runs: bash reads a script while executing it, and editing a running
   # script made it execute shifted code
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(git -C "$HERE" rev-parse --show-toplevel)"
# Cleanup of the root-owned files run-in-docker.sh leaves in the staged copy (Go caches, test output).
ALPINE=alpine:3.24.4@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf
COMMIT_REV=HEAD
usage() { sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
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
  # run-in-docker.sh runs as root and leaves root-owned files in the copy
  docker run --rm -v "$OUT:/o" "$ALPINE" sh -c 'rm -rf /o/src /o/empty-home' >/dev/null 2>&1 || true
  rm -rf "$CP" "${OUT:?}/empty-home" 2>/dev/null || true
}
trap cleanup EXIT
git -C "$REPO" archive "$COMMIT" | tar -x -C "$CP"
echo "==> Go unit tests: commit $COMMIT ($COMMIT_REV); output $OUT"

case "$(uname -m)" in x86_64) arch=amd64 ;; aarch64) arch=arm64 ;; *) arch="$(uname -m)" ;; esac
set +e
docker_config="${DOCKER_CONFIG:-$HOME/.docker}"
# COMMIT_SHA and REPO_INFO given here: the Makefile would ask git, which finds the repository around the copy
# -shuffle=on runs the tests of each package in a random order (the seed is in the log: -shuffle=<seed> repeats
# it), so a test that depends on another's leftovers fails; -race (amd64: the race detector's platform in the
# test image) finds data races, as NGINX Gateway Fabric runs its tests. GO_TEST_FLAGS overrides both.
flags="${GO_TEST_FLAGS-$([ "$arch" = amd64 ] && echo "-race -shuffle=on" || echo "-shuffle=on")}"
echo "go test flags: ${flags:-none}"
DOCKER_CONFIG="$docker_config" HOME="$OUT/empty-home" make -C "$CP" test ARCH="$arch" COMMIT_SHA="git-$SHORT" \
  REPO_INFO=https://github.com/XBP-Europe/ingress-nginx GO_TEST_FLAGS="$flags" > "$OUT/test.log" 2>&1
rc=$?
set -e
{
  echo "commit=$COMMIT ref=$COMMIT_REV exit=$rc go-test-flags=${flags:-none}"
  sed 's/\x1b\[[0-9;]*m//g; s/\r$//' "$OUT/test.log" > "$OUT/test.txt"
  echo "packages: $(grep -cE '^ok\s' "$OUT/test.txt") ok, $(grep -cE '^FAIL\s' "$OUT/test.txt") failed"
  grep -aE '^(FAIL\s|--- FAIL)' "$OUT/test.txt" | head -40 || true
} | tee "$OUT/summary.txt"
[ "$rc" = 0 ] || tail -30 "$OUT/test.txt"
exit "$rc"
}
