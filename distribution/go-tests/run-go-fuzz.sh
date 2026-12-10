#!/usr/bin/env bash
# Go native fuzzing of the controller's input validation (xbp patch 0021): `go test -fuzz` of each target below
# for FUZZTIME, on a staged copy of one commit (git archive), in the e2e-test-runner image the commit's
# build/run-in-docker.sh pins (as run-go-tests.sh), as the calling user. The targets' seeds run in every
# `go test` anyway; this explores beyond them. A failing input is kept in the output directory (go's corpus
# file, testdata/fuzz/<target>/<hash>: add it to the package's testdata/fuzz to keep it as a regression seed).
#
#   distribution/go-tests/run-go-fuzz.sh [--commit REV] [--fuzztime D]
#   --commit REV     the commit to fuzz, any git revision                                   [HEAD]
#   --fuzztime D     go's -fuzztime per target (60s, 10m, 1000000x)                          [2m]
#
# Targets: the annotation validators (internal/ingress/annotations/parser FuzzValidators: an accepted value is
# ASCII and cannot end, quote or comment an nginx directive) and the regex path check
# (internal/ingress/inspector FuzzValidateRegexPaths: a named capture group RE2 finds is refused).
# Exit: 0 when no target failed. Log and summary: distribution/go-tests/work/fuzz-g<commit>-<time>/.
{  # parsed as a whole before it runs: bash reads a script while executing it, and editing a running
   # script made it execute shifted code
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(git -C "$HERE" rev-parse --show-toplevel)"
TARGETS="internal/ingress/annotations/parser:FuzzValidators internal/ingress/inspector:FuzzValidateRegexPaths"
COMMIT_REV=HEAD
FUZZTIME=2m
usage() { sed -n '2,/^# Exit:/p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
while [ $# -gt 0 ]; do
  case "$1" in
    --commit) COMMIT_REV="$2"; shift 2 ;;
    --fuzztime) FUZZTIME="$2"; shift 2 ;;
    -h|--help) usage ;;
    *) echo "unknown argument $1" >&2; usage ;;
  esac
done
[[ "$FUZZTIME" =~ ^[0-9]+(s|m|h|x)$ ]] || { echo "--fuzztime: a number with s, m, h or x" >&2; exit 2; }
COMMIT="$(git -C "$REPO" rev-parse -q --verify "$COMMIT_REV^{commit}")" || { echo "--commit $COMMIT_REV is no commit of $REPO" >&2; exit 2; }
SHORT="${COMMIT:0:8}"
OUT="$HERE/work/fuzz-g$SHORT-$(date +%Y%m%dT%H%M%S)"
CP="$OUT/src"
mkdir -p "$CP" "$OUT/cache" "$OUT/modcache"
# Go's module cache is read-only
cleanup() { chmod -R u+w "$OUT/modcache" 2>/dev/null || true; rm -rf "$CP" "$OUT/cache" "$OUT/modcache"; }
trap cleanup EXIT
git -C "$REPO" archive "$COMMIT" | tar -x -C "$CP"
IMAGE="$(sed -n 's/^E2E_IMAGE=\${E2E_IMAGE:-\(.*\)}$/\1/p' "$CP/build/run-in-docker.sh")"
[[ "$IMAGE" =~ @sha256:[0-9a-f]{64}$ ]] || { echo "no digest-pinned E2E_IMAGE in $SHORT's build/run-in-docker.sh" >&2; exit 1; }
echo "==> fuzzing commit $COMMIT ($COMMIT_REV), $FUZZTIME per target; output $OUT"

rc=0
: > "$OUT/summary.txt"
for t in $TARGETS; do
  pkg="${t%%:*}"; fn="${t##*:}"
  set +e
  docker run --rm --user "$(id -u):$(id -g)" -e HOME=/tmp -e GOCACHE=/cache -e GOMODCACHE=/modcache \
    -v "$CP:/go/src/k8s.io/ingress-nginx" -v "$OUT/cache:/cache" -v "$OUT/modcache:/modcache" \
    -w /go/src/k8s.io/ingress-nginx --entrypoint go "$IMAGE" \
    test "./$pkg" -run '^$' -fuzz "^$fn\$" -fuzztime "$FUZZTIME" > "$OUT/$fn.log" 2>&1
  trc=$?
  set -e
  [ "$trc" = 0 ] || rc=1
  if [ -d "$CP/$pkg/testdata/fuzz/$fn" ]; then
    mkdir -p "$OUT/testdata/$pkg"; cp -r "$CP/$pkg/testdata/fuzz/$fn" "$OUT/testdata/$pkg/"
  fi
  { echo "$fn ($pkg): exit $trc; $(grep -aE '^fuzz: elapsed' "$OUT/$fn.log" | tail -1)"
    grep -aE -- '--- FAIL|Failing input written|_test.go:[0-9]+:' "$OUT/$fn.log" | head -6 || true
  } | tee -a "$OUT/summary.txt"
done
exit "$rc"
}
