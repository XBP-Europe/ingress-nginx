#!/usr/bin/env bash
# Tests of images/nginx/rootfs/xbp/apk-overrides.sh (Alpine packages one architecture takes from edge) against a
# stub apk (its database as apk keeps it, a world file it pins as `apk add NAME=VERSION` does):
#   - arm64 with busybox 1.38.0-r9: the three packages from edge at r13, their checksums checked, the world file as
#     before (no pin), nothing else changed, the repository given to apk is edge's;
#   - another architecture, or the packages already at r13 or newer: nothing installed, each line reported as
#     one that can go;
#   - fails: apk changes another package too, installs another build (checksum), a package that is not installed,
#     a malformed line; usage (exit 2);
#   - this repository's list: well-formed lines, Q1 checksums.
#
#   distribution/ci/test-apk-overrides.sh
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
SCRIPT="$ROOT/images/nginx/rootfs/xbp/apk-overrides.sh"
LIST="$ROOT/images/nginx/rootfs/xbp/apk-overrides"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
pass=0 fail=0
ok() { # NAME COMMAND...: exit 0
  local name="$1"; shift; local rc=0; "$@" > "$T/last" 2>&1 || rc=$?
  if [ "$rc" -eq 0 ]; then echo "ok    $name"; pass=$((pass + 1))
  else echo "FAIL  $name (exit $rc)"; sed 's/^/        /' "$T/last"; fail=$((fail + 1)); fi
}
fails() { # NAME PATTERN COMMAND...: exit 1 with PATTERN in the output (the failure is the one meant)
  local name="$1" pat="$2"; shift 2; local rc=0; "$@" > "$T/last" 2>&1 || rc=$?
  if [ "$rc" -eq 1 ] && grep -qE "$pat" "$T/last"; then echo "ok    $name"; pass=$((pass + 1))
  else echo "FAIL  $name (exit $rc, expected 1 and /$pat/)"; sed 's/^/        /' "$T/last"; fail=$((fail + 1)); fi
}
mkdir -p "$T/bin"
cat > "$T/bin/apk" <<'STUB'
#!/usr/bin/env bash
# a stub apk: STATE/db (P:/V:/C: entries), STATE/world; `add` takes NAME=VERSION and installs it with the checksum
# STUB_SUM_<NAME> (default the "edge" one) and pins it in the world file; STUB_ALSO=NAME-VERSION also replaces another
set -euo pipefail
case "$1" in
  version) [ "$2" = "-t" ]; if [ "$3" = "$4" ]; then echo "="; elif [ "$(printf '%s\n%s\n' "$3" "$4" | sort -V | head -1)" = "$3" ]; then echo "<"; else echo ">"; fi ;;
  info) awk 'BEGIN { RS = ""; FS = "\n" } { for (i = 1; i <= NF; i++) { if ($i ~ /^P:/) p = substr($i, 3); if ($i ~ /^V:/) v = substr($i, 3) } print p "-" v }' "$STATE/db" ;;
  add)
    shift; repo=""
    while [ $# -gt 0 ]; do case "$1" in --no-cache) shift ;; --repository) repo="$2"; shift 2 ;; *) break ;; esac; done
    echo "$repo" > "$STATE/repo-used"
    set_pkg() { # NAME VERSION SUM
      python3 -I - "$STATE/db" "$1" "$2" "$3" <<'PY'
import sys
path, name, ver, csum = sys.argv[1:5]
blocks = [b for b in open(path).read().split("\n\n") if b.strip()]
out = []
for b in blocks:
    lines = b.split("\n")
    if f"P:{name}" in lines:
        b = "\n".join(f"V:{ver}" if l.startswith("V:") else f"C:{csum}" if l.startswith("C:") else l for l in lines)
    out.append(b)
open(path, "w").write("\n\n".join(out) + "\n\n")
PY
    }
    for spec in "$@"; do
      name="${spec%%=*}" ver="${spec#*=}"
      var="STUB_SUM_${name//-/_}"; sum="${!var:-Q1edge-$name=}"
      set_pkg "$name" "$ver" "$sum"
      echo "$name=$ver" >> "$STATE/world"
    done
    if [ -n "${STUB_ALSO:-}" ]; then set_pkg "${STUB_ALSO%%-*}" "${STUB_ALSO#*-}" Q1other=; fi ;;
  *) echo "stub apk: $*" >&2; exit 9 ;;
esac
STUB
chmod +x "$T/bin/apk"
setup() { # VERSION -> a fresh STATE with busybox, busybox-binsh, ssl_client at VERSION and musl
  rm -rf "$T/state"; mkdir -p "$T/state"
  printf 'P:musl\nV:1.2.6-r7\nC:Q1musl=\n\n' > "$T/state/db"
  for p in busybox busybox-binsh ssl_client; do printf 'P:%s\nV:%s\nC:Q1old-%s=\n\n' "$p" "$1" "$p" >> "$T/state/db"; done
  printf 'alpine-baselayout\nbusybox\nssl_client\n' > "$T/state/world"; cp "$T/state/world" "$T/world-before"
}
cat > "$T/list" <<'L'
# test
arm64 busybox 1.38.0-r13 Q1edge-busybox=
arm64 busybox-binsh 1.38.0-r13 Q1edge-busybox-binsh=
arm64 ssl_client 1.38.0-r13 Q1edge-ssl_client=
L
run() { STATE="$T/state" APK="$T/bin/apk" APK_DB="$T/state/db" APK_WORLD="$T/state/world" EDGE_REPO=https://edge.example/main \
  PATH="$T/bin:$PATH" sh "$SCRIPT" "$@"; }
export -f run 2>/dev/null || true

setup 1.38.0-r9
ok "arm64 with r9: the three from edge" run arm64 "$T/list"
ok "  … installed at r13 with the edge checksums, musl untouched" sh -c "
  grep -c '^V:1.38.0-r13' '$T/state/db' | grep -qx 3 && grep -q '^C:Q1edge-ssl_client=' '$T/state/db' && grep -q '^V:1.2.6-r7' '$T/state/db'"
ok "  … the world file as before (no version pin)" cmp -s "$T/state/world" "$T/world-before"
ok "  … apk was given edge's repository" grep -qx https://edge.example/main "$T/state/repo-used"
setup 1.38.0-r9
run amd64 "$T/list" > "$T/out" 2>&1
ok "amd64: nothing to override, nothing installed" sh -c "
  grep -q 'nothing to override on amd64' '$T/out' && grep -c '^V:1.38.0-r9' '$T/state/db' | grep -qx 3 && [ ! -e '$T/state/repo-used' ]"
for v in 1.38.0-r13 1.38.0-r14; do
  setup "$v"; run arm64 "$T/list" > "$T/out" 2>&1
  ok "arm64 already at $v: nothing installed, the three lines can go" sh -c "
    grep -c 'can go' '$T/out' | grep -qx 3 && grep -q 'nothing to override' '$T/out' && [ ! -e '$T/state/repo-used' ]"
done
setup 1.38.0-r9
fails "apk also changes another package: fails" 'not exactly the overrides were installed: .*musl-1.2.7-r0' env STUB_ALSO=musl-1.2.7-r0 bash -c "$(declare -f run); T='$T' SCRIPT='$SCRIPT'; run arm64 '$T/list'"
setup 1.38.0-r9
fails "another build than the line names (checksum): fails" 'busybox 1.38.0-r13 is another build' env STUB_SUM_busybox=Q1tampered= bash -c "$(declare -f run); T='$T' SCRIPT='$SCRIPT'; run arm64 '$T/list'"
setup 1.38.0-r9; printf 'arm64 curl 8.24.0-r0 Q1x=\n' > "$T/list-curl"
fails "a package that is not installed: fails" 'curl is not installed' run arm64 "$T/list-curl"
setup 1.38.0-r9; printf 'arm64 busybox 1.38.0-r13\n' > "$T/list-bad"
fails "a malformed line: fails" 'malformed line' run arm64 "$T/list-bad"
ok "usage (exit 2)" sh -c "sh '$SCRIPT' arm64 >/dev/null 2>&1; [ \$? -eq 2 ]"
# shellcheck disable=SC2016  # an awk program: its fields are awk's
ok "this repository's list: well-formed, Q1 checksums, Docker architecture names" awk '
  /^#/ || NF == 0 { next }
  NF != 4 || $1 !~ /^(amd64|arm64)$/ || $3 !~ /^[0-9][0-9a-z._]*-r[0-9]+$/ || $4 !~ /^Q1[A-Za-z0-9+\/]{27}=$/ { bad = 1; print "bad: " $0 }
  END { exit bad }' "$LIST"
echo "$pass of $((pass + fail)) cases pass"
[ "$fail" -eq 0 ]
