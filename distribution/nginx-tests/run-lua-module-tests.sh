#!/usr/bin/env bash
# The Lua modules' own tests against the nginx of one commit, under AddressSanitizer: lua-nginx-module and
# stream-lua-nginx-module at build.sh's commits, compiled into that commit's nginx and patch series with its
# LuaJIT (system malloc, API checks, asserts) and Lua libraries, running the curated test files of
# images/nginx/tests-lua/files.txt and our own images/nginx/tests-lua/t/*.t (OpenResty's Test::Nginx::Socket).
# Their own CI runs these files against their nginx and module set; this runs them against ours.
#
#   distribution/nginx-tests/run-lua-module-tests.sh [--commit REV] [FILE.t ...]
#   --commit REV     the commit to test, any git revision                                   [HEAD]
#   FILE.t           only these, verbosely: http/NNN-name.t, stream/NNN-name.t, xbp/name.t
#   JOBS=N           parallel test files                                                    [nproc, at most 8]
#   KEEP=1           keep the image
#
# The harness is images/nginx/tests-lua (Dockerfile, build.sh, run.sh), staged from the commit by git archive.
# Exit: the test run's exit code. Log and summary: distribution/nginx-tests/work/lua-g<commit>-<time>/.
{  # parsed as a whole before it runs: bash reads a script while executing it, and editing a running
   # script made it execute shifted code
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(git -C "$HERE" rev-parse --show-toplevel)"
COMMIT_REV=HEAD
usage() { sed -n '2,/^# Exit:/p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
while [ $# -gt 0 ]; do
  case "$1" in
    --commit) COMMIT_REV="$2"; shift 2 ;;
    -h|--help) usage ;;
    --*) echo "unknown option $1" >&2; usage ;;
    *) break ;;
  esac
done
COMMIT="$(git -C "$REPO" rev-parse -q --verify "$COMMIT_REV^{commit}")" || { echo "--commit $COMMIT_REV is no commit of $REPO" >&2; exit 2; }
SHORT="${COMMIT:0:8}"
git -C "$REPO" cat-file -e "$COMMIT:images/nginx/tests-lua/Dockerfile" 2>/dev/null ||
  { echo "$SHORT has no images/nginx/tests-lua (the harness)" >&2; exit 2; }
OUT="$HERE/work/lua-g$SHORT-$(date +%Y%m%dT%H%M%S)"
CTX="$OUT/context"
mkdir -p "$CTX"
git -C "$REPO" archive "$COMMIT" images/nginx/rootfs images/nginx/tests-lua | tar -x -C "$CTX" --strip-components=2
IMAGE="ingress-nginx-distribution/lua-module-tests:g$SHORT"
echo "==> commit $COMMIT ($COMMIT_REV); output $OUT"
start=$(date +%s)
docker build --progress=plain -f "$CTX/tests-lua/Dockerfile" -t "$IMAGE" "$CTX" > "$OUT/build.log" 2>&1 ||
  { tail -40 "$OUT/build.log"; echo "image build failed (log: $OUT/build.log)" >&2; exit 1; }
built=$(date +%s)
rm -rf "$CTX"
set +e
# root + NET_ADMIN: run.sh makes 0.0.0.0/8 unreachable in the container, then runs the tests as tester
docker run --rm --user root --cap-add NET_ADMIN ${JOBS:+-e "JOBS=$JOBS"} "$IMAGE" "$@" > "$OUT/test.log" 2>&1
rc=$?
set -e
[ "${KEEP:-0}" = 1 ] || docker rmi -f "$IMAGE" >/dev/null 2>&1 || true
{
  echo "commit=$COMMIT ref=$COMMIT_REV image=$IMAGE build=$((built - start))s test=$(( $(date +%s) - built ))s exit=$rc"
  grep -aE '^(nginx=|==> |Files=|Result:)' "$OUT/test.log" || true
  grep -aE 'ERROR: AddressSanitizer|^t/[^ ]*\.t +\.\. +(Failed|Dubious)|Failed tests:' "$OUT/test.log" | head -40 || true
} | tee "$OUT/summary.txt"
exit "$rc"
}
