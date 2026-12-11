#!/usr/bin/env bash
# nginx's own test suite (github.com/nginx/nginx-tests, ~500 files) against the nginx of one commit: its
# version, its patch series (images/nginx/rootfs/patches/) and the core configure flags of its build.sh,
# compiled with AddressSanitizer. Test::Nginx fails a file on any sanitizer report in the error log, so every
# test is also a memory-safety check of the patch series. Without it the series is covered only by "it
# applies and compiles", the smoke test and the e2e suite, which exercise the controller, not nginx itself.
#
# The harness is images/nginx/tests (from chainguard-forks/ingress-nginx PR #54): its Dockerfile and
# build-nginx.sh read the version, sha256, patch loop and configure flags from the build.sh they are given,
# here the commit's images/nginx/rootfs, staged by git archive (the working tree stays as it is).
#
#   distribution/nginx-tests/run-nginx-tests.sh [options] [FILE.t ...]    FILE.t: only these files, verbosely
#                                                           (upstream names such as proxy.t, t/NAME.t ours)
#   --commit REV        the commit to test, any git revision                          [HEAD]
#   --flavor F          patched    the series as committed                                       [patched]
#                       keep-root  the series without 00_drop-alias-root.patch: the 25 files that use root or
#                                  alias (h2.t, limit_rate.t, gzip.t, ssi.t, ...) then run against the other
#                                  patches; the harness's own t/harness.t is left out (it expects 00 applied)
#                       pristine   stock nginx of the same version, no series (the negative control)
#   --suite COMMIT      nginx-tests commit instead of the harness's pin (full sha; e.g. newer tests)
#   --sanitizer S       asan: AddressSanitizer; ubsan: UndefinedBehaviorSanitizer (-fsanitize=undefined
#                       but alignment; a report fails its test file)                           [asan]
#   --mode M            run the suite with M, repeatable (one image, one run per mode)       [plain]
#                       plain      the configurations as written
#                       aio        TEST_NGINX_GLOBALS_HTTP="aio on; directio 0; tcp_nopush on;" (file AIO, amd64)
#                       aio-write  TEST_NGINX_GLOBALS_HTTP="aio threads; aio_write on;" (thread pools)
#                       aio and aio-write are nginx's own CI reruns: file reads and temp-file writes through
#                       the AIO paths, which the plain run never takes
#   JOBS=N              parallel test files (the harness caps at 16: more collide on ports)
#   KEEP=1              keep the build context (staged rootfs) and the image; default: logs only
#
# Limits (as the harness's): the third-party modules (Lua, ModSecurity, OpenTelemetry, ...) are left out; the
# binary is built on Ubuntu 24.04 (glibc: AddressSanitizer does not support musl) against its OpenSSL 3.0,
# not Alpine's 3.5 — TLS-library-dependent behaviour is not covered. Files whose configuration uses root
# or alias are skipped on the patched build (00_drop-alias-root.patch removes both directives); keep-root
# runs them against the rest of the series.
# Own Test::Nginx files go into distribution/nginx-tests/t/ and run with the harness's t/.
# Exit: 0 when every mode passed, else a failed run's exit code. Logs and summary:
#       distribution/nginx-tests/work/g<commit>-<flavor>-<sanitizer>-<time>/.
{  # parsed as a whole before it runs: bash reads a script while executing it, and editing a running
   # script made it execute shifted code
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(git -C "$HERE" rev-parse --show-toplevel)"
COMMIT_REV=HEAD
FLAVOR=patched
SUITE=""
SANITIZER=asan
MODES=()
usage() { sed -n '2,/^#       distribution\/nginx-tests\/work/p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
while [ $# -gt 0 ]; do
  case "$1" in
    --commit) COMMIT_REV="$2"; shift 2 ;;
    --flavor) FLAVOR="$2"; shift 2 ;;
    --suite) SUITE="$2"; shift 2 ;;
    --mode) MODES+=("$2"); shift 2 ;;
    --sanitizer) SANITIZER="$2"; shift 2 ;;
    -h|--help) usage ;;
    --*) echo "unknown option $1" >&2; usage ;;
    *) break ;;
  esac
done
COMMIT="$(git -C "$REPO" rev-parse -q --verify "$COMMIT_REV^{commit}")" || { echo "--commit $COMMIT_REV is no commit of $REPO" >&2; exit 2; }
SHORT="${COMMIT:0:8}"
case "$FLAVOR" in patched|keep-root|pristine) ;; *) echo "--flavor must be patched, keep-root or pristine" >&2; exit 2 ;; esac
case "$SANITIZER" in asan|ubsan) ;; *) echo "--sanitizer must be asan or ubsan" >&2; exit 2 ;; esac
[ ${#MODES[@]} -gt 0 ] || MODES=(plain)
for m in "${MODES[@]}"; do
  case "$m" in
    plain|aio-write) ;;
    aio) [ "$(uname -m)" = x86_64 ] || { echo "--mode aio needs --with-file-aio, which the harness adds on amd64 only" >&2; exit 2; } ;;
    *) echo "--mode must be plain, aio or aio-write" >&2; exit 2 ;;
  esac
done
[ -z "$SUITE" ] || [[ "$SUITE" =~ ^[0-9a-f]{40}$ ]] || { echo "--suite needs a full commit sha" >&2; exit 2; }
[ "$(uname -m)" = x86_64 ] || echo "note: $(uname -m) host; the harness was measured on amd64 only" >&2
git -C "$REPO" cat-file -e "$COMMIT:images/nginx/tests/Dockerfile" 2>/dev/null ||
  { echo "$SHORT has no images/nginx/tests (the harness)" >&2; exit 2; }

OUT="$HERE/work/g$SHORT-$FLAVOR-$SANITIZER-$(date +%Y%m%dT%H%M%S)"
CTX="$OUT/context"
mkdir -p "$CTX"
echo "==> commit $COMMIT ($COMMIT_REV), flavor $FLAVOR, $SANITIZER, modes ${MODES[*]}; output $OUT"

git -C "$REPO" archive "$COMMIT" images/nginx/rootfs images/nginx/tests | tar -x -C "$CTX" --strip-components=2
shopt -s nullglob
if [ "$FLAVOR" = keep-root ]; then
  drop=("$CTX"/rootfs/patches/00_drop-alias-root.patch)
  [ ${#drop[@]} = 1 ] || { echo "keep-root: no 00_drop-alias-root.patch in the series" >&2; exit 1; }
  rm "${drop[0]}" "$CTX/tests/t/harness.t"
fi
version="$(sed -n 's/^export NGINX_VERSION=//p' "$CTX/rootfs/build.sh")"
echo "staged: nginx $version, $(find "$CTX/rootfs/patches" -type f | wc -l) patches in the series"
for t in "$HERE"/t/*.t; do cp "$t" "$CTX/tests/t/"; done

build_args=(--build-arg "FLAVOR=${FLAVOR/keep-root/patched}" --build-arg "SANITIZER=$SANITIZER")
if [ -n "$SUITE" ]; then
  # Another suite commit: its sha256 from a download here (the Dockerfile checks it), and the harness's
  # fixture patch only if that commit does not contain its change yet.
  curl -fsSL -o "$OUT/suite.tar.gz" "https://github.com/nginx/nginx-tests/archive/$SUITE.tar.gz"
  build_args+=(--build-arg "NGINX_TESTS_COMMIT=$SUITE"
               --build-arg "NGINX_TESTS_SHA256=$(sha256sum "$OUT/suite.tar.gz" | cut -d' ' -f1)")
  mkdir -p "$OUT/suite"; tar -xzf "$OUT/suite.tar.gz" -C "$OUT/suite" --strip-components=1
  for fp in "$CTX"/tests/nginx-tests-*fixture*.patch; do
    if patch -d "$OUT/suite" -p1 -R --dry-run --silent < "$fp" >/dev/null 2>&1; then
      echo "suite $SUITE already contains $(basename "$fp"): not applied"
      sed -i "/$(basename "$fp")/d" "$CTX/tests/Dockerfile"
    fi
  done
  rm -rf "$OUT/suite" "$OUT/suite.tar.gz"
fi

IMAGE="ingress-nginx-distribution/nginx-tests:g$SHORT-$FLAVOR-$SANITIZER${SUITE:+-${SUITE:0:9}}"
start=$(date +%s)
docker build --progress=plain -f "$CTX/tests/Dockerfile" "${build_args[@]}" -t "$IMAGE" "$CTX" > "$OUT/build.log" 2>&1 ||
  { tail -40 "$OUT/build.log"; echo "image build failed (log: $OUT/build.log)" >&2; exit 1; }
built=$(date +%s)
echo "image $IMAGE built in $((built - start)) s"
[ "${KEEP:-0}" = 1 ] || rm -rf "$CTX"
rc=0
{ echo "commit=$COMMIT ref=$COMMIT_REV flavor=$FLAVOR sanitizer=$SANITIZER nginx=$version suite=${SUITE:-harness pin} image=$IMAGE"
  echo "build=$((built - start))s"; } | tee "$OUT/summary.txt"
for mode in "${MODES[@]}"; do
  # the plain run's log keeps its old name, test.log
  log="$OUT/test.log"; [ "$mode" = plain ] || log="$OUT/test-$mode.log"
  env_args=(${JOBS:+-e "JOBS=$JOBS"})
  case "$mode" in
    aio) env_args+=(-e "TEST_NGINX_GLOBALS_HTTP=aio on; directio 0; tcp_nopush on;") ;;
    aio-write) env_args+=(-e "TEST_NGINX_GLOBALS_HTTP=aio threads; aio_write on;") ;;
  esac
  t0=$(date +%s)
  set +e
  docker run --rm "${env_args[@]}" "$IMAGE" "$@" > "$log" 2>&1
  mrc=$?
  set -e
  [ "$mrc" = 0 ] || rc="$mrc"
  {
    echo "--- mode $mode: test=$(( $(date +%s) - t0 ))s exit=$mrc log=$(basename "$log")"
    # -a: the logs can hold binary bytes (the error logs of the rerun). "|| true": a grep without a match
    # exits 1, and with set -e + pipefail that was the script's exit status on every passing run (both
    # flavors "Result: PASS", the CI step failed)
    grep -aE '^(nginx version|running [0-9]+ files|Files=|Result:)' "$log" || true
    echo "skipped files: $(grep -acE '^skip ' "$log" || true)"
    grep -aE 'ERROR: AddressSanitizer|runtime error:|SUMMARY: UndefinedBehaviorSanitizer|^t?[^ ]*\.t +\.\. +(Failed|Dubious)|Failed tests:' "$log" | head -40 || true
    # how workers ended, from the rerun's error logs: a sanitizer that halts exits with code 1, which nginx
    # logs as a notice, not an alert ("no alerts" passes)
    echo "worker exits in the rerun: $(grep -acE 'process [0-9]+ exited (with code [1-9]|on signal)' "$log" || true)"
    grep -aE 'process [0-9]+ exited (with code [1-9]|on signal)|Sanitizer' "$log" | sed -E 's/^[0-9/: ]+//; s/[0-9]+#[0-9]+/N#N/; s/process [0-9]+/process N/' |
      sort | uniq -c | sort -rn | head -10 || true
  } | tee -a "$OUT/summary.txt"
done
[ "${KEEP:-0}" = 1 ] || docker rmi -f "$IMAGE" >/dev/null 2>&1 || true
echo "exit=$rc" | tee -a "$OUT/summary.txt"
exit "$rc"
}
