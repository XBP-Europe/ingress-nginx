#!/usr/bin/env bash
# Tests of the weekly refresh's detection (detect.sh, against a stub docker and crane) and decision (decide.sh):
#   - detect: the pending changes of the latest release and of the original build (one simulation when they are
#     the same image), the original's GeoIP label; no release yet; it fails, never reporting "nothing pending",
#     when apk cannot reach its repositories, when the image does not pull, and without the GeoIP label;
#   - decide: nothing new waits for nothing; a new database or a package change on both architectures starts a
#     refresh; a package change on one architecture only waits while the other has nothing to refresh against
#     its original build, and starts when it has (an earlier refresh's packages, or the new database); a missing
#     detection or a malformed checksum fails.
#
#   distribution/refresh/test-detect.sh
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
FIX="$T/fix"; mkdir -p "$T/bin" "$FIX"; export FIX
cat > "$T/bin/docker" <<'STUB'
#!/usr/bin/env bash
# docker run --rm --user 0 --entrypoint sh IMAGE -c ...: $FIX/sim-<digest hex> as the output, $FIX/rc-<hex> as
# the exit code (0); no fixture: the image does not pull
[ "$1" = run ] || exit 2
img="$7"; h="${img##*sha256:}"; echo "$h" >> "$FIX/simulated"
[ -f "$FIX/sim-$h" ] || { echo "docker: Error response from daemon: manifest unknown" >&2; exit 125; }
cat "$FIX/sim-$h"; exit "$(cat "$FIX/rc-$h" 2>/dev/null || echo 0)"
STUB
cat > "$T/bin/crane" <<'STUB'
#!/usr/bin/env bash
# crane config IMAGE: $FIX/config-<digest hex>
[ "$1" = config ] || exit 2
h="${2##*sha256:}"; [ -f "$FIX/config-$h" ] || { echo "MANIFEST_UNKNOWN" >&2; exit 1; }
cat "$FIX/config-$h"
STUB
chmod +x "$T/bin/docker" "$T/bin/crane"; export PATH="$T/bin:$PATH"

pass=0; fail=0
check() { # NAME expect-ok|expect-fail COMMAND...
  local name="$1" want="$2" rc=0; shift 2
  "$@" > "$T/out" 2>&1 || rc=$?
  if { [ "$want" = expect-ok ] && [ "$rc" = 0 ]; } || { [ "$want" = expect-fail ] && [ "$rc" = 1 ]; }; then
    pass=$((pass + 1)); echo "ok    $name"
  else
    fail=$((fail + 1)); echo "FAIL  $name (exit $rc)"; sed 's/^/      /' "$T/out"
  fi
}
hex() { printf "%064d" "$1"; }
P=ghcr.example/x/ingress-nginx; G_OLD="$(printf 'a%.0s' {1..64})"; G_NEW="$(printf 'b%.0s' {1..64})"
plan() { # FILE N PUB_AMD64 ORIG_AMD64 PUB_ARM64 ORIG_ARM64 [GEOIP of the latest release]
  jq -n --argjson n "$2" --arg pa "sha256:$(hex "$3")" --arg oa "sha256:$(hex "$4")" --arg pr "sha256:$(hex "$5")" \
    --arg or "sha256:$(hex "$6")" --arg g "${7:-$G_OLD}" '{version: "v1.15.19", n: $n, record: {},
    published: {amd64: $pa, arm64: $pr}, original: {amd64: $oa, arm64: $or}, geoip_sha256: $g}' > "$1"
}
sim() { # DIGEST_NUMBER EXIT_CODE LINE...
  local h; h="$(hex "$1")"; echo "$2" > "$FIX/rc-$h"; shift 2
  { echo "fetch https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/APKINDEX.tar.gz"; printf '%s\n' "$@"; echo "OK: 25 MiB in 50 packages"; } > "$FIX/sim-$h"
}
config() { # DIGEST_NUMBER [GEOIP]: an image config with the GeoIP label (none with "-")
  if [ "${2:-}" = - ]; then echo '{"config": {"Labels": {}}}' > "$FIX/config-$(hex "$1")"
  else jq -n --arg g "${2:-$G_OLD}" '{config: {Labels: {"eu.xbp-europe.geoip.sha256": $g}}}' > "$FIX/config-$(hex "$1")"; fi
}
UP1='(1/2) Upgrading libcrypto3 (3.5.9-r0 -> 3.5.10-r0)'; UP2='(2/2) Upgrading libssl3 (3.5.9-r0 -> 3.5.10-r0)'

# detect.sh
jq -n '{version: "v1.15.19", n: null}' > "$T/plan-none.json"
check "detect: no published release yet" expect-ok sh -c "'$HERE/detect.sh' '$T/plan-none.json' amd64 $P | jq -e '.published == null'"
plan "$T/plan-first.json" 16 1 1 2 2; sim 1 0 "$UP1" "$UP2"; config 1
first() {
  rm -f "$FIX/simulated"; "$HERE/detect.sh" "$T/plan-first.json" amd64 "$P" > "$T/d.json"
  jq -e --arg g "$G_OLD" '(.pending | length) == 2 and .original_pending == .pending and .original_geoip_sha256 == $g' "$T/d.json" &&
    [ "$(wc -l < "$FIX/simulated")" = 1 ]
}
check "detect: the first release (published = original) is simulated once, its changes and GeoIP label" expect-ok first
plan "$T/plan-later.json" 20 3 1 4 2; sim 3 0 "$UP1"
later() {
  "$HERE/detect.sh" "$T/plan-later.json" amd64 "$P" > "$T/d.json"
  jq -e '(.pending | length) == 1 and (.original_pending | length) == 2' "$T/d.json"
}
check "detect: a refresh (published != original): new since the release, and since the original build" expect-ok later
sim 5 99 'WARNING: fetching https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/APKINDEX.tar.gz: DNS: transient error' \
  'ERROR: Not continuing due to stale/unavailable repositories.'
plan "$T/plan-offline.json" 21 5 5 2 2; config 5
check "detect: apk cannot reach its repositories (exit 99): fails" expect-fail "$HERE/detect.sh" "$T/plan-offline.json" amd64 "$P"
plan "$T/plan-nopull.json" 22 6 6 2 2; config 6
check "detect: the image does not pull: fails" expect-fail "$HERE/detect.sh" "$T/plan-nopull.json" amd64 "$P"
plan "$T/plan-nolabel.json" 23 7 7 2 2; sim 7 0; config 7 -
check "detect: an original build without its GeoIP label: fails" expect-fail "$HERE/detect.sh" "$T/plan-nolabel.json" amd64 "$P"

# decide.sh
det() { # FILE ARCH PENDING ORIGINAL_PENDING [ORIGINAL GEOIP]
  jq -n --arg a "$2" --argjson p "$3" --argjson o "$4" --arg g "${5:-$G_OLD}" '{arch: $a, published: "x", original: "y",
    pending: [range($p) | "(\(. + 1)/\($p)) Upgrading p\(.)"], original_pending: [range($o) | "u\(.)"], original_geoip_sha256: $g}' > "$1"
}
decide() { # WANT_REFRESH JQ_CHECK PLAN DBIP DETECT...
  local want="$1" q="$2"; shift 2
  "$HERE/decide.sh" "$@" > "$T/dec.json" && cat "$T/dec.json" && jq -e --argjson w "$want" ".refresh == \$w and ($q)" "$T/dec.json"
}
check "decide: no release yet: no refresh" expect-ok decide false '.reason == "no published release yet"' "$T/plan-none.json" "$G_OLD"
det "$T/a0.json" amd64 0 0; det "$T/r0.json" arm64 0 0
check "decide: nothing new: no refresh" expect-ok decide false '.waiting == []' "$T/plan-first.json" "$G_OLD" "$T/a0.json" "$T/r0.json"
check "decide: a new GeoIP database: a refresh" expect-ok decide true '.geoip_changed' "$T/plan-first.json" "$G_NEW" "$T/a0.json" "$T/r0.json"
det "$T/a2.json" amd64 2 2; det "$T/r2.json" arm64 2 2
check "decide: package changes on both architectures: a refresh" expect-ok decide true '.pending == 4' "$T/plan-first.json" "$G_OLD" "$T/a2.json" "$T/r2.json"
check "decide: a change on amd64 only, arm64 has nothing to refresh: waits, says arm64" expect-ok \
  decide false '.waiting == ["arm64"] and (.reason | contains("arm64"))' "$T/plan-first.json" "$G_OLD" "$T/a2.json" "$T/r0.json"
det "$T/r-earlier.json" arm64 0 3
check "decide: a change on amd64 only, arm64 has an earlier refresh's packages: a refresh" expect-ok \
  decide true '.waiting == []' "$T/plan-later.json" "$G_OLD" "$T/a2.json" "$T/r-earlier.json"
det "$T/r-geo.json" arm64 0 0  # its original build has the old database
plan "$T/plan-geo.json" 24 3 1 4 2 "$G_NEW"
check "decide: a change on amd64 only, arm64's original has an older database than the release's: a refresh" expect-ok \
  decide true '.waiting == [] and (.geoip_changed | not)' "$T/plan-geo.json" "$G_NEW" "$T/a2.json" "$T/r-geo.json"
check "decide: a missing detection fails" expect-fail "$HERE/decide.sh" "$T/plan-first.json" "$G_OLD" "$T/a2.json"
check "decide: a malformed DB-IP checksum fails" expect-fail "$HERE/decide.sh" "$T/plan-first.json" abc "$T/a2.json" "$T/r2.json"

echo "$pass of $((pass + fail)) cases pass"
[ "$fail" = 0 ]
