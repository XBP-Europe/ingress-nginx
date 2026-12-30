#!/usr/bin/env bash
# The refresh guard's test suite (plan §9.5), on real refreshes built by build-refresh.sh from real baselines:
# alpine:3.24.4 (pinned by digest, older than its mirror) with controller-like files at the protected paths and
# an old GeoIP database. Baseline "libs" already has every update but those of libcrypto3, libssl3 and zlib, so its
# refresh upgrades those libraries only and runs no script or trigger; baseline "busybox" has none of the updates,
# so its refresh runs busybox's scripts and trigger. Then:
#   - the libraries-only refresh runs no script or trigger and passes; the busybox refresh is manual (the system
#     account its script appends, the reviewed rule) and nothing else; a refresh that removes a package is manual;
#   - a GeoIP-only refresh (baseline "current", every package up to date) builds with an empty .apk set and
#     passes; that baseline with its own database has nothing to refresh;
#   - each bad candidate (fixtures.py: the refresh with one thing changed) fails at the step the plan names.
# Step 1 (refresh-guard.sh: the provenance from the release workflow, the .apk set it binds) with a throwaway
# cosign key; step 5 (the live release) needs production and is tested there. Downloads Alpine packages from Alpine's mirror (the owner's go, 2026-12-07).
#
#   distribution/refresh/test-guard.sh       tools from registry/fetch-tools.sh into distribution/refresh/work/bin
#
# Exit 0 when every case passes. Log: distribution/refresh/work/test-guard-<time>.log.
set -euo pipefail
# No default build attestations: with Docker's containerd image store (Docker 29, the ubuntu-26.04 runners) a build
# otherwise stores an index of the image and a provenance attestation, which docker save and docker push carry
# along; with the classic store (Docker 28) builds have none. Our provenance comes from the release workflow.
export BUILDX_NO_DEFAULT_ATTESTATIONS=1
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REGISTRY_IMAGE=registry:3.1.5@sha256:4462e9291b968e7103f505f94c7613450e6939a5e74809470b3984353f116e8e
# its own pin, not the build's: it must stay older than Alpine's mirror when the other pins move (Renovate
# leaves it alone), or a real refresh would find nothing to upgrade
ALPINE=alpine:3.24.4@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf
WORK="$HERE/work"; mkdir -p "$WORK"
LOG="$WORK/test-guard-$(date -u +%Y%m%dT%H%M%S).log"
"$HERE/../registry/fetch-tools.sh" "$WORK/bin" >/dev/null
export PATH="$WORK/bin:$PATH" REGISTRY_PLAIN_HTTP=1
case "$(uname -m)" in x86_64) ARCH=amd64 ;; aarch64|arm64) ARCH=arm64 ;; *) echo "unsupported machine" >&2; exit 2 ;; esac
T="$(mktemp -d -p "$WORK" guard-test-XXXXXX)"; NAME="xbp-guard-test-$$"
# shellcheck disable=SC2317  # called by the trap
cleanup() {
  docker rm -f "$NAME" >/dev/null 2>&1 || true
  docker image ls -q --filter "reference=xbp-guard-fixture-$$:*" --filter "reference=localhost:${PORT:-0}/*/*" | sort -u |
    xargs -r docker rmi -f >/dev/null 2>&1 || true
  docker run --rm -v "$T:/t" --entrypoint sh "$ALPINE" -c 'rm -rf /t/*' >/dev/null 2>&1 || true
  rm -rf "$T"
}
trap cleanup EXIT
docker run -d --name "$NAME" -p 127.0.0.1::5000 "$REGISTRY_IMAGE" >/dev/null
PORT="$(docker port "$NAME" 5000/tcp | head -1 | sed 's/.*://')"; S="localhost:$PORT/staging/controller"
for _ in $(seq 1 30); do curl -fsS "http://localhost:$PORT/v2/" >/dev/null 2>&1 && break; sleep 1; done

# the GeoIP databases: the baseline's old one, the refresh's new one (as geoip/fetch-dbip.sh writes them)
geoip() { # DIR RELEASE CONTENT
  mkdir -p "$1"; printf '%s' "$3" > "$1/GeoLite2-Country.mmdb"
  local s; s="$(sha256sum "$1/GeoLite2-Country.mmdb" | cut -d' ' -f1)"
  sed -n '/^cat > "$OUT\/DBIP-LICENSE.txt" <<EOF$/,/^EOF$/p' "$HERE/../geoip/fetch-dbip.sh" | sed '1d;$d' |
    sed "s#\$release#$2#; s#\$url#https://download.db-ip.com/fixture-$2.mmdb.gz#; s#\$sha256#$s#" > "$1/DBIP-LICENSE.txt"
  printf 'DBIP_RELEASE=%s\nDBIP_URL=%s\nDBIP_SHA1=-\nDBIP_SHA256=%s\n' "$2" "https://download.db-ip.com/fixture-$2.mmdb.gz" "$s" > "$1/dbip.env"
}
geoip "$T/geoip-old" 2026-11 "fixture database 2026-11"; geoip "$T/geoip-new" 2026-12 "fixture database 2026-12"
# shellcheck disable=SC1091
. "$T/geoip-new/dbip.env"

baseline() { # NAME PRE_UPGRADE -> the pushed baseline <repository>@<digest>
  mkdir -p "$T/ctx-$1"; cp "$T/geoip-old/GeoLite2-Country.mmdb" "$T/geoip-old/DBIP-LICENSE.txt" "$T/ctx-$1/"
  cat > "$T/ctx-$1/Dockerfile" <<EOF
FROM $ALPINE
RUN ${2:-true}
RUN mkdir -p /etc/nginx/template /usr/local/nginx/sbin /etc/ingress-controller/geoip && \
    printf 'controller\n' > /nginx-ingress-controller && chmod 0755 /nginx-ingress-controller && \
    printf 'nginx template\n' > /etc/nginx/template/nginx.tmpl && printf 'nginx\n' > /usr/local/nginx/sbin/nginx
COPY GeoLite2-Country.mmdb DBIP-LICENSE.txt /etc/ingress-controller/geoip/
LABEL eu.xbp-europe.geoip.release="2026-11" \
      eu.xbp-europe.geoip.sha256="$(sha256sum "$T/geoip-old/GeoLite2-Country.mmdb" | cut -d' ' -f1)" \
      org.opencontainers.image.source="https://github.com/XBP-Europe/ingress-nginx"
EOF
  docker build -q --platform "linux/$ARCH" -t "xbp-guard-fixture-$$:$1" "$T/ctx-$1" >/dev/null
  docker tag "xbp-guard-fixture-$$:$1" "$S:baseline-$1"; docker push -q "$S:baseline-$1" >/dev/null
  echo "$S@$(crane digest --insecure "$S:baseline-$1")"
}
echo "baselines and their refreshes (apk from Alpine's mirror) ..."
# all but the libraries: any other update can run a script or trigger (musl-utils' files in /usr/bin set off
# busybox's trigger since musl 1.2.6-r5), and the cases that need a refresh without one would lose their premise
BL="$(baseline libs 'apk upgrade --no-cache --ignore libcrypto3 libssl3 zlib')"; BB="$(baseline busybox)"
for b in libs busybox; do
  v="BL"; [ "$b" = busybox ] && v="BB"
  GEOIP_DIR="$T/geoip-new" "$HERE/build-refresh.sh" "${!v}" "$ARCH" "$S" "refresh-$b" "$T/out-$b" >> "$LOG" 2>&1 ||
    { echo "the $b refresh did not build (log: $LOG); its end:" >&2; tail -n 40 "$LOG" | sed 's/^/  /' >&2; exit 1; }
done
CL="$S@$(jq -r .refresh.digest "$T/out-libs/build.json")"; CB="$S@$(jq -r .refresh.digest "$T/out-busybox/build.json")"
echo "libs refresh: $(jq -c '.packages.upgraded | keys' "$T/out-libs/build.json")"
echo "busybox refresh: $(jq -c '.packages.upgraded | keys' "$T/out-busybox/build.json")"

pass=0; fail=0
guard() { # BASELINE CANDIDATE SET_DIR -> verdict JSON in $T/v.json, its exit code
  local rc=0
  python3 -I "$HERE/guard.py" "$1" "$2" "$3" "$ARCH" "$DBIP_SHA256" "$DBIP_RELEASE" "$DBIP_URL" > "$T/v.json" 2>>"$LOG" || rc=$?
  { echo "-- guard $2"; jq -c '{verdict, ran: .scripts_ran, findings: [.findings[] | {step, class, finding: .finding[:160], path, unattributed, attributed}]}' "$T/v.json"; } >> "$LOG" 2>&1
  return "$rc"
}
case_() { # NAME VERDICT STEP TEXT BASELINE CANDIDATE [SET_DIR]: the verdict, and a finding of that step containing TEXT
  local name="$1" want="$2" step="$3" text="$4" rc=0 got
  echo "== $name" >> "$LOG"
  guard "$5" "$6" "${7:-$T/out-libs/apk-set}" || rc=$?
  got="$(jq -r .verdict "$T/v.json" 2>/dev/null || echo none)"
  if [ "$got" = "$want" ] && { [ -z "$text" ] || jq -e --argjson s "$step" --arg t "$text" \
       'any(.findings[]; .step == $s and (.finding | contains($t)))' "$T/v.json" >/dev/null; }; then
    pass=$((pass + 1)); echo "ok    $name"
  else
    fail=$((fail + 1)); echo "FAIL  $name (verdict $got, exit $rc; want $want${text:+ at step $step: $text})"
  fi
}
bad() { # NAME STEP TEXT BASE MUTATION...: the libs refresh (or BASE's) changed by fixtures.py; must fail
  local name="$1" step="$2" text="$3" base="$4" cand d; shift 4
  cand="$CL"; [ "$base" = busybox ] && cand="$CB"
  if ! d="$(python3 -I "$HERE/fixtures.py" "$cand" "bad-$pass-$fail" "$@" 2>>"$LOG")"; then
    fail=$((fail + 1)); echo "FAIL  $name (the fixture did not build)"; return
  fi
  local b="$BL" set="$T/out-libs/apk-set"; [ "$base" = busybox ] && b="$BB" set="$T/out-busybox/apk-set"
  case_ "$name" fail "$step" "$text" "$b" "$S@$d" "$set"
}

case_ "the libraries-only refresh passes" pass 0 "" "$BL" "$CL"
if jq -e '.scripts_ran == []' "$T/v.json" >/dev/null; then
  pass=$((pass + 1)); echo "ok    the libraries-only refresh runs no script or trigger"
else # the premise of "an unowned new file when no script or trigger ran"
  fail=$((fail + 1))
  echo "FAIL  the libraries-only refresh runs no script or trigger (it ran $(jq -c .scripts_ran "$T/v.json"):" \
    "one of the libraries' updates now runs it: take that library off baseline libs' --ignore list)"
fi
case_ "the busybox refresh is manual: the system account its script appends" manual 3 "reviewed rule: system accounts" \
  "$BB" "$CB" "$T/out-busybox/apk-set"
lib="$(grep -m1 -E '^(zlib|libcrypto3)$' < <(jq -r '.packages.upgraded | keys[]' "$T/out-libs/build.json"))"
libfile="$(python3 -I -c '
import sys; sys.path.insert(0, sys.argv[1]); import apk, glob
p = apk.Package(glob.glob(sys.argv[2] + "/" + sys.argv[3] + "-*.apk")[0], sys.argv[1] + "/keys/" + sys.argv[4])
print(sorted(f for f, e in p.files.items() if e["type"] == "f" and "/lib/" in f and ".so" in f)[0])' "$HERE" "$T/out-libs/apk-set" "$lib" "$([ "$ARCH" = amd64 ] && echo x86_64 || echo aarch64)")"
echo "library under test: $lib ($libfile)"

bad "a file added under /usr/local/nginx" 3 "protected path" libs add-file /usr/local/nginx/sbin/evil x
bad "a replaced controller binary" 3 "protected path" libs replace-file /nginx-ingress-controller evil
bad "a library replaced with content that is not its package's" 3 "owned by $lib" libs replace-file "$libfile" evil
bad "a symlink pointing a library elsewhere" 3 "owned by $lib" libs symlink "$libfile" /tmp/evil
bad "a whiteout deleting a template in /etc/nginx" 3 "protected path" libs whiteout /etc/nginx/template/nginx.tmpl
bad "a forged apk database entry for a file not in the package" 3 "package payload" libs db-add-file "$lib" forged
bad "a changed ENTRYPOINT" 4 "beyond the refresh's own fields" libs entrypoint /bin/sh
bad "a changed ENV" 4 "beyond the refresh's own fields" libs env EVIL=1
bad "two extra layers" 2 "not exactly one more" libs extra-layer
bad "a changed base layer" 2 "differs from the baseline" libs base-layer
bad "a layer that does not match its manifest (size)" 2 "does not match its digest or size" libs size-mismatch
# registries refuse to store a foreign or non-distributable layer without its URLs, so this one is checked on
# the manifest alone: step 2 refuses it before fetching anything
case_py() { # NAME PYTHON: a check of guard.py's functions without a registry
  if python3 -I -c "import sys; sys.path.insert(0, '$HERE'); import guard; $2" >> "$LOG" 2>&1; then
    pass=$((pass + 1)); echo "ok    $1"
  else
    fail=$((fail + 1)); echo "FAIL  $1"
  fi
}
for t in application/vnd.docker.image.rootfs.foreign.diff.tar.gzip application/vnd.oci.image.layer.nondistributable.v1.tar+gzip; do
  case_py "a foreign or non-distributable layer ($t)" "
g = guard.Guard(); base = {'layers': [{'mediaType': 'application/vnd.docker.image.rootfs.diff.tar.gzip', 'digest': 'sha256:' + 'a' * 64, 'size': 1}]}
cand = {'layers': base['layers'] + [{'mediaType': '$t', 'digest': 'sha256:' + 'b' * 64, 'size': 1}]}
assert guard.step2(g, base, cand, 'r@sha256:' + 'c' * 64) is None
assert any(f['step'] == 2 and 'not a plain layer' in f['finding'] for f in g.findings), g.findings"
done
bad "a layer with urls" 2 "urls" libs urls
bad "an appended diff_id that does not match the layer" 4 "diff_ids" libs diffid-mismatch
bad "a wrong refresh-of" 4 "eu.xbp-europe.refresh-of" libs refresh-of "sha256:$(printf '0%.0s' {1..64})"
bad "a GeoIP file whose sha256 differs from the refresh's" 3 "GeoIP" libs replace-file /etc/ingress-controller/geoip/GeoLite2-Country.mmdb other
bad "a directory entry that changes /etc's mode" 3 "directory entry" libs dir-mode /etc 0777
bad "a changed /etc/apk/world" 3 "world changed" libs world-append evil
bad "an apk.log in the layer" 3 "apk database" libs add-apklog
bad "a device file" 3 "device" libs device /dev/evil
bad "an opaque whiteout" 3 "opaque" libs opaque /usr/lib
bad "an unowned new file when no script or trigger ran" 3 "no script or trigger ran" libs add-file /usr/share/unowned x
bad "a trigger rewriting a file another package ships" 3 "unchanged package" libs replace-file /etc/ssl/certs/ca-certificates.crt evil
bad "an extra label" 4 "label" libs label evil.label x
bad "a second history entry" 4 "history" libs history
bad "an updated library left out of the layer (database new, file old)" 3 "owned by $lib" libs drop "$libfile"
wh="$(grep -m1 '/\.wh\.' < <(crane blob --insecure "$S@$(crane manifest --insecure "$CL" | jq -r '.layers[-1].digest')" | tar -tz) || true)"
if [ -n "$wh" ]; then
  bad "an old file left behind (its deletion marker left out)" 3 "left over" libs drop "/$wh"
else
  echo "skip  an old file left behind: this refresh deletes no file"
fi
# a trigger effect together with a real finding: the strictest class decides
d="$(python3 -I "$HERE/fixtures.py" "$CB" trig-1 add-file /usr/share/trigger-written x 2>>"$LOG")"
d="$(python3 -I "$HERE/fixtures.py" "$S@$d" trig-2 replace-file /nginx-ingress-controller evil 2>>"$LOG")"
case_ "a trigger-written file together with another finding fails" fail 3 "protected path" "$BB" "$S@$d" "$T/out-busybox/apk-set"
d="$(python3 -I "$HERE/fixtures.py" "$CB" trig-3 add-file /usr/share/trigger-written x 2>>"$LOG")"
case_ "a trigger-written unowned file alone is manual, unattributed" manual 3 "unowned paths while scripts or triggers ran" \
  "$BB" "$S@$d" "$T/out-busybox/apk-set"
# a GeoIP-only refresh: every package of the baseline current, so the refresh installs none and its .apk set is
# empty (oras attach once got a literal ./*.apk then); with its own database there is nothing to refresh
ok_() { # NAME COMMAND...: the command succeeds
  if { echo "== $1"; "${@:2}"; } >> "$LOG" 2>&1; then pass=$((pass + 1)); echo "ok    $1"; else fail=$((fail + 1)); echo "FAIL  $1"; fi
}
BC="$(baseline current 'apk upgrade --no-cache')"
geoip_only() {
  GEOIP_DIR="$T/geoip-new" "$HERE/build-refresh.sh" "$BC" "$ARCH" "$S" refresh-current "$T/out-current" || return 1
  jq -e '(.packages.upgraded | length) + (.packages.added | length) + (.packages.removed | length) == 0' \
    "$T/out-current/build.json" && jq -e '.packages == []' "$T/out-current/apk-set/apk-set.json"
}
nothing_to_refresh() {
  GEOIP_DIR="$T/geoip-old" "$HERE/build-refresh.sh" "$BC" "$ARCH" "$S" refresh-none "$T/out-none" > "$T/none.txt" 2>&1 ||
    { cat "$T/none.txt"; return 1; }
  cat "$T/none.txt"; grep -qx 'nothing to refresh' "$T/none.txt" && [ ! -e "$T/out-none/build.json" ]
}
ok_ "a GeoIP-only refresh builds, with an empty .apk set" geoip_only
CC="$S@$(jq -r .refresh.digest "$T/out-current/build.json" 2>/dev/null || echo none)"
case_ "the GeoIP-only refresh passes" pass 0 "" "$BC" "$CC" "$T/out-current/apk-set"
ok_ "the same baseline with its own database: nothing to refresh, nothing pushed" nothing_to_refresh
# a copy of the baseline that fails (the staging package being created by the other architecture's job) is tried
# again, its error shown without credentials; one that keeps failing ends the refresh after its attempts
REAL_CRANE="$(command -v crane)"; mkdir -p "$T/crane-once" "$T/crane-never"
FAKE_ERR='PUT https://registry/v2/x/manifests/y: DENIED: Bearer abcdefghij.klmnopqrstuvwxyz token=supersecret123 ghs_0123456789abcdefghijABCDEFGHIJ'
cat > "$T/crane-once/crane" <<EOF
#!/usr/bin/env bash
case " \$* " in *" push "*) if [ ! -e '$T/copy-failed' ]; then touch '$T/copy-failed'; echo '$FAKE_ERR' >&2; exit 1; fi ;; esac
exec '$REAL_CRANE' "\$@"
EOF
cat > "$T/crane-never/crane" <<EOF
#!/usr/bin/env bash
case " \$* " in *" push "*) echo '$FAKE_ERR' >&2; exit 1 ;; esac
exec '$REAL_CRANE' "\$@"
EOF
chmod +x "$T/crane-once/crane" "$T/crane-never/crane"
retried_copy() {
  PATH="$T/crane-once:$PATH" COPY_RETRY_SECONDS=0 GEOIP_DIR="$T/geoip-new" \
    "$HERE/build-refresh.sh" "$BC" "$ARCH" "$S-retry" refresh-retry "$T/out-retry" > "$T/retry.txt" 2>&1 ||
    { cat "$T/retry.txt"; return 1; }
  cat "$T/retry.txt"; [ -e "$T/copy-failed" ] && grep -q 'attempt 1 of 5 failed: .*\[redacted\]' "$T/retry.txt" &&
    ! grep -q -E 'abcdefghij|klmnopqrst|supersecret123|ghs_0123' "$T/retry.txt" && [ -e "$T/out-retry/build.json" ]
}
failing_copy() {
  if PATH="$T/crane-never:$PATH" COPY_ATTEMPTS=2 COPY_RETRY_SECONDS=0 GEOIP_DIR="$T/geoip-new" \
    "$HERE/build-refresh.sh" "$BC" "$ARCH" "$S-never" refresh-never "$T/out-never" > "$T/never.txt" 2>&1; then
    cat "$T/never.txt"; return 1
  fi
  cat "$T/never.txt"; grep -q 'cannot copy the baseline into .* (2 attempts)' "$T/never.txt" &&
    ! grep -q -E 'abcdefghij|supersecret123|ghs_0123' "$T/never.txt"
}
ok_ "a baseline copy that fails once is tried again, its error redacted" retried_copy
ok_ "one that keeps failing ends the refresh after its attempts" failing_copy

# the .apk set
mkdir -p "$T/set-missing" "$T/set-extra"; cp "$T/out-libs/apk-set/"*.apk "$T/set-missing/"; rm "$T/set-missing/$lib-"*.apk
case_ "an .apk set that lacks a package" fail 3 "package payload: the .apk set has no $lib" "$BL" "$CL" "$T/set-missing"
cp "$T/out-libs/apk-set/"*.apk "$T/out-busybox/apk-set/busybox-"*.apk "$T/set-extra/"
case_ "an .apk set with an extra package" fail 3 "which this refresh does not install" "$BL" "$CL" "$T/set-extra"
mkdir -p "$T/set-tampered"; cp "$T/out-libs/apk-set/"*.apk "$T/set-tampered/"
for f in "$T/set-tampered/$lib-"*.apk; do printf 'x' >> "$f"; done
case_ "a tampered .apk (no longer what Alpine signed)" fail 3 "package payload" "$BL" "$CL" "$T/set-tampered"

# a removed package: its database entry gone, its files whited out
rm_pkg="$(crane blob --insecure "$S@$(crane manifest --insecure "$CL" | jq -r '.layers[-1].digest')" | tar -xzO lib/apk/db/installed |
  awk -v RS= '/\nP:scanelf\n/ {print "scanelf"}' | head -1)"
if [ -n "$rm_pkg" ]; then
  d="$(python3 -I "$HERE/fixtures.py" "$CL" removed remove-package scanelf 2>>"$LOG")"
  case_ "a refresh that removes a package is manual" manual 3 "is removed" "$BL" "$S@$d"
else
  echo "skip  a removed package: the refresh's database has no scanelf"
fi

# step 1: refresh-guard.sh, the provenance and the .apk set it binds
cd "$T"; export COSIGN_PASSWORD=""
cosign generate-key-pair >/dev/null 2>&1; cosign generate-key-pair --output-key-prefix other >/dev/null 2>&1
cosign signing-config create --out sc.json >/dev/null 2>&1
GITHUB_SHA="$(git -C "$HERE" rev-parse HEAD)"
export GITHUB_SERVER_URL=https://github.com GITHUB_REPOSITORY=XBP-Europe/ingress-nginx GITHUB_REF=refs/heads/main \
  GITHUB_SHA GITHUB_EVENT_NAME=workflow_dispatch GITHUB_REPOSITORY_ID=1 \
  GITHUB_REPOSITORY_OWNER_ID=2 RUNNER_ENVIRONMENT=github-hosted GITHUB_RUN_ID=3 GITHUB_RUN_ATTEMPT=1
attest() { # KEY_PREFIX CANDIDATE PREDICATE
  cosign attest --yes --allow-http-registry --key "$1.key" --signing-config sc.json --type slsaprovenance1 \
    --predicate "$3" "$2" >> "$LOG" 2>&1
}
"$HERE/../release/provenance.py" refresh "$T/out-libs/build.json" .github/workflows/release.yml > prov-libs.json
"$HERE/../release/provenance.py" refresh "$T/out-busybox/build.json" .github/workflows/release.yml > prov-busybox.json
rg() { # NAME VERDICT TEXT BASELINE CANDIDATE: refresh-guard.sh with the throwaway key
  local rc=0 got
  echo "== $1" >> "$LOG"
  VERIFY_KEY=cosign.pub "$HERE/refresh-guard.sh" "$4" "$5" "$ARCH" "$DBIP_SHA256" "$DBIP_RELEASE" "$DBIP_URL" > v1.json 2>>"$LOG" || rc=$?
  jq -c '{verdict, findings: [.findings[] | {step, finding: .finding[:160]}]}' v1.json >> "$LOG" 2>&1 || true
  got="$(jq -r .verdict v1.json 2>/dev/null || echo none)"
  if [ "$got" = "$2" ] && { [ -z "$3" ] || jq -e --arg t "$3" 'any(.findings[]; (.finding | contains($t)))' v1.json >/dev/null; }; then
    pass=$((pass + 1)); echo "ok    $1"
  else
    fail=$((fail + 1)); echo "FAIL  $1 (verdict $got, exit $rc; want $2${3:+: $3})"
  fi
}
rg "step 1: an unsigned candidate" fail "no provenance" "$BB" "$CB"
attest other "$CB" prov-busybox.json
rg "step 1: a candidate signed by another key" fail "no provenance" "$BB" "$CB"
attest cosign "$CL" prov-libs.json
rg "step 1-4: the signed libraries-only refresh, its bound .apk set pulled by digest, passes" pass "" "$BL" "$CL"
if [ -f "$T/out-current/build.json" ]; then
  "$HERE/../release/provenance.py" refresh "$T/out-current/build.json" .github/workflows/release.yml > prov-current.json
  attest cosign "$CC" prov-current.json
fi
rg "step 1-4: the signed GeoIP-only refresh, its empty .apk set pulled by digest, passes" pass "" "$BC" "$CC"
jq '(.buildDefinition.resolvedDependencies[] | select(.name == "apk-set")) |= (.digest.sha256 = "'"$(jq -r .apk_set.digest "$T/out-libs/build.json" | cut -d: -f2)"'")' \
  prov-busybox.json > prov-busybox-other-set.json
attest cosign "$CB" prov-busybox-other-set.json
rg "step 1: a provenance that binds another image's .apk set" fail "belongs to" "$BB" "$CB"
d="$(python3 -I "$HERE/fixtures.py" "$CL" noset label x.unbound 1 2>>"$LOG")"
jq 'del(.buildDefinition.resolvedDependencies[] | select(.name == "apk-set"))' prov-libs.json > prov-noset.json
attest cosign "$S@$d" prov-noset.json
rg "step 1: a provenance that binds no .apk set" fail "binds no .apk set" "$BL" "$S@$d"

echo "$pass of $((pass + fail)) cases pass (log: $LOG)"
[ "$fail" = 0 ]
