#!/usr/bin/env bash
# OWASP CRS's own regression suite (tests/regression/tests: several thousand requests, run by go-ftw) against
# the libmodsecurity, PCRE and CRS rules of a controller image — what CRS runs per release for its target
# modsec3-nginx, here with this repository's nginx, ModSecurity build and the rules the image ships. A
# mismatch between libmodsecurity, PCRE and CRS (a rule that no longer matches, or matches too much) shows
# here before a deployment that blocks runs into it; the build's own CRS check is a hand-picked handful.
#
#   distribution/crs-tests/run-crs-tests.sh [options] IMAGE
#   --commit REV      the commit whose build.sh pins the CRS version and commit of the tests  [HEAD]
#                     (the image must ship that CRS version)
#   --prod-limits     keep the image's SecPcreMatchLimit/-Recursion (1000) instead of the test setup's 100000:
#                     shows which tests hit the PCRE limits a deployment runs with
#   FTW_ARGS='-i ^942'   extra go-ftw arguments (e.g. only one rule family)
#   EXTRA_MODSEC='SecRuleRemoveById 942100'   a directive after the rules (a negative control: its tests fail)
#
# Setup as CRS's tests/docker-compose.yml (modsec3-nginx): the albedo backend (pinned digest), DetectionOnly,
# blocking paranoia level 4, the test lengths (arg 400, total 6400, file 64100, combined 65535), response body
# access incl. JSON, one worker (go-ftw reads markers from the error log), the marker rule 999999 for the
# X-CRS-Test header, CRS's test plugins, and CRS's nginx overrides (tests/regression/nginx-overrides.yaml).
# The tests come from the CRS commit build.sh pins (git, verified like the build); go-ftw is the version
# CRS's workflow uses at that tag, pinned by sha256. Nothing is pushed; no cluster.
# Results: distribution/crs-tests/work/<image tag>-<time>/ (ftw.log, summary.txt, error.log of nginx). summary.txt
# also counts CRS's nginx overrides and warns when a CRS update adds some (OVERRIDES_KNOWN).
# With CRS's tests run this repository's own, distribution/crs-tests/tests/*.yaml (same format; test ids from
# 9001 on, so they never collide with CRS's own for the same rule), e.g. the libinjection regressions.
# Test-only rules those cases need (rules/xbp-test-rules.conf, e.g. 9449090: the scope of a regex exclusion)
# load after CRS's rules; they are not in the image.
{  # parsed as a whole before it runs: bash reads a script while executing it, and editing a running
   # script made it execute shifted code
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(git -C "$HERE" rev-parse --show-toplevel)"
COMMIT_REV=HEAD
# The newer of the CRS release's go-ftw (v4.31.0's test.yml: 2.3.0) and CRS main's: since 2.6.0 go-ftw fails on a
# test file it cannot parse instead of skipping it (CRS #4885), and the run below also checks the test count.
# renovate: datasource=github-releases depName=coreruleset/go-ftw
FTW_VERSION=v2.8.0
FTW_SHA256=05c764379ffe0d3ea9319b7123534720c101ced282696dfa1e385aedbe8782bd   # ftw_2.8.0_linux_amd64.tar.gz (the release's ftw-checksums.txt)
ALBEDO=ghcr.io/coreruleset/albedo:0.3.0@sha256:843ed01d28f48b594dcc0278ea9403175a0bf40ec065432040b796f589e89507
# only runs the static ftw binary in the nginx container's network namespace
RUNNER=alpine:3.25.1@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e
PROD_LIMITS=0
usage() { sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
while [ $# -gt 0 ]; do
  case "$1" in
    --commit) COMMIT_REV="$2"; shift 2 ;;
    --prod-limits) PROD_LIMITS=1; shift ;;
    -h|--help) usage ;;
    --*) echo "unknown option $1" >&2; usage ;;
    *) break ;;
  esac
done
[ $# = 1 ] || usage
IMAGE="$1"
COMMIT="$(git -C "$REPO" rev-parse -q --verify "$COMMIT_REV^{commit}")" || { echo "--commit $COMMIT_REV is no commit of $REPO" >&2; exit 2; }
[ "$(uname -m)" = x86_64 ] || { echo "go-ftw is pinned for linux/amd64" >&2; exit 2; }
build_sh="$(git -C "$REPO" show "$COMMIT:images/nginx/rootfs/build.sh")"
CRS_VERSION="$(sed -n 's/^export OWASP_MODSECURITY_CRS_VERSION=//p' <<<"$build_sh")"
CRS_COMMIT="$(sed -n 's/^export OWASP_MODSECURITY_CRS_COMMIT=//p' <<<"$build_sh")"
[[ "$CRS_VERSION" =~ ^v4\. ]] && [[ "$CRS_COMMIT" =~ ^[0-9a-f]{40}$ ]] ||
  { echo "CRS version/commit not found in images/nginx/rootfs/build.sh of ${COMMIT:0:8}" >&2; exit 2; }
docker image inspect "$IMAGE" >/dev/null 2>&1 || docker pull -q "$IMAGE" >/dev/null
img_crs="$(docker run --rm --entrypoint sh "$IMAGE" -c 'grep -o "OWASP_CRS/[0-9.]*" /etc/nginx/owasp-modsecurity-crs/crs-setup.conf | head -1')"
[ "$img_crs" = "OWASP_CRS/${CRS_VERSION#v}" ] || { echo "the image has $img_crs, build.sh of ${COMMIT:0:8} pins $CRS_VERSION" >&2; exit 1; }

tag="${IMAGE##*:}"; tag="${tag%%@*}"
suffix=""; [ "$PROD_LIMITS" = 0 ] || suffix=-prod-limits
OUT="$HERE/work/$tag-$(date +%Y%m%dT%H%M%S)$suffix"
mkdir -p "$OUT/conf" "$OUT/logs" "$HERE/work/bin"
chmod 0777 "$OUT/logs"
NAME="crs-tests-$$"
cleanup() {
  docker rm -f "$NAME-nginx" "$NAME-backend" >/dev/null 2>&1 || true
  docker network rm "$NAME" >/dev/null 2>&1 || true
  rm -rf "$OUT/crs"
}
trap cleanup EXIT
echo "==> CRS $CRS_VERSION regression suite against $IMAGE; output $OUT"

# CRS tests at the commit the image's rules come from (a tag can move; the build checks the same commit)
git clone -q --depth 1 --branch "$CRS_VERSION" https://github.com/coreruleset/coreruleset "$OUT/crs" 2>/dev/null
[ "$(git -C "$OUT/crs" rev-parse HEAD)" = "$CRS_COMMIT" ] || { echo "coreruleset $CRS_VERSION is not $CRS_COMMIT" >&2; exit 1; }
# this repository's own cases (distribution/crs-tests/tests/, e.g. libinjection regressions) run with CRS's
mkdir -p "$OUT/crs/tests/regression/tests/XBP-EUROPE"
cp "$HERE"/tests/*.yaml "$OUT/crs/tests/regression/tests/XBP-EUROPE/"
FTW="$HERE/work/bin/ftw-$FTW_VERSION"
if [ ! -x "$FTW" ]; then
  curl -fsSL -o "$HERE/work/bin/ftw.tar.gz" \
    "https://github.com/coreruleset/go-ftw/releases/download/$FTW_VERSION/ftw_${FTW_VERSION#v}_linux_amd64.tar.gz"
  echo "$FTW_SHA256  $HERE/work/bin/ftw.tar.gz" | sha256sum -c --quiet - || { echo "go-ftw checksum mismatch" >&2; exit 1; }
  tar -xzf "$HERE/work/bin/ftw.tar.gz" -C "$HERE/work/bin" ftw && mv "$HERE/work/bin/ftw" "$FTW" && rm "$HERE/work/bin/ftw.tar.gz"
fi

# ModSecurity: the image's modsecurity.conf, then the test setup's differences
{
  echo "Include /etc/nginx/modsecurity/modsecurity.conf"
  echo "SecRuleEngine DetectionOnly"
  echo "SecAuditEngine Off"
  echo "SecResponseBodyAccess On"
  echo "SecResponseBodyMimeType text/plain text/html text/xml application/json"
  echo "SecResponseBodyLimit 1048576"
  [ "$PROD_LIMITS" = 1 ] || { echo "SecPcreMatchLimit 100000"; echo "SecPcreMatchLimitRecursion 100000"; }
  echo "Include /crs-test/conf/crs-setup.conf"
  echo "Include /crs-test/plugins/*-config.conf"
  echo "Include /crs-test/plugins/*-before.conf"
  echo "Include /etc/nginx/owasp-modsecurity-crs/rules/*.conf"
  echo "Include /crs-test/plugins/*-after.conf"
  echo "Include /crs-test/conf/xbp-test-rules.conf"   # test-only rules for this repository's own cases (rules/)
  [ -z "${EXTRA_MODSEC:-}" ] || echo "$EXTRA_MODSEC"
} > "$OUT/conf/main.conf"
cp "$HERE/rules/xbp-test-rules.conf" "$OUT/conf/"
v="${CRS_VERSION#v}"
{
  cat "$OUT/crs/crs-setup.conf.example"
  cat <<EOF

# --- CRS test setup (tests/docker-compose.yml: BLOCKING_PARANOIA, ARG_LENGTH, TOTAL_ARG_LENGTH,
# MAX_FILE_SIZE, COMBINED_FILE_SIZES, CRS_ENABLE_TEST_MARKER) ---
SecAction "id:900000,phase:1,pass,t:none,nolog,tag:'OWASP_CRS',ver:'OWASP_CRS/$v',setvar:tx.blocking_paranoia_level=4"
SecAction "id:900320,phase:1,pass,t:none,nolog,tag:'OWASP_CRS',ver:'OWASP_CRS/$v',setvar:tx.arg_length=400"
SecAction "id:900330,phase:1,pass,t:none,nolog,tag:'OWASP_CRS',ver:'OWASP_CRS/$v',setvar:tx.total_arg_length=6400"
SecAction "id:900340,phase:1,pass,t:none,nolog,tag:'OWASP_CRS',ver:'OWASP_CRS/$v',setvar:tx.max_file_size=64100"
SecAction "id:900350,phase:1,pass,t:none,nolog,tag:'OWASP_CRS',ver:'OWASP_CRS/$v',setvar:tx.combined_file_sizes=65535"
# Write the value from the X-CRS-Test header as a marker to the log
SecRule REQUEST_HEADERS:X-CRS-Test "@rx ^.*\$" \\
    "id:999999,phase:1,pass,t:none,log,msg:'%{MATCHED_VAR}',ctl:ruleRemoveById=1-999999"
EOF
} > "$OUT/conf/crs-setup.conf"
for id in 900000 900320 900330 900340 900350 999999; do   # active once: the example has them commented out
  [ "$(grep -cE "^[^#]*id:$id," "$OUT/conf/crs-setup.conf")" = 1 ] || { echo "rule $id not exactly once in crs-setup.conf" >&2; exit 1; }
done
cat > "$OUT/conf/nginx.conf" <<'EOF'
load_module /etc/nginx/modules/ngx_http_modsecurity_module.so;
worker_processes 1;
pid /tmp/crs-nginx.pid;
error_log /crs-test/logs/error.log info;
events { worker_connections 1024; }
http {
  access_log off;
  server {
    listen 80 default_server;
    modsecurity on;
    modsecurity_rules_file /crs-test/conf/main.conf;
    location / {
      client_max_body_size 0;
      proxy_set_header Host $host;
      proxy_pass http://backend:80;
    }
  }
}
EOF

docker network create "$NAME" >/dev/null
docker run -d --name "$NAME-backend" --network "$NAME" --network-alias backend "$ALBEDO" --port 80 >/dev/null
docker run -d --name "$NAME-nginx" --network "$NAME" --user 0 --entrypoint nginx \
  -v "$OUT/conf:/crs-test/conf:ro" -v "$OUT/crs/tests/regression/plugins:/crs-test/plugins:ro" \
  -v "$OUT/logs:/crs-test/logs" "$IMAGE" -c /crs-test/conf/nginx.conf -g 'daemon off;' >/dev/null
ftw() { docker run --rm --network "container:$NAME-nginx" -v "$FTW:/ftw:ro" -v "$OUT/crs/tests:/tests:ro" \
          -v "$OUT/logs:/logs" "$RUNNER" /ftw "$@"; }
for _ in $(seq 1 30); do
  [ "$(docker run --rm --network "container:$NAME-nginx" "$RUNNER" wget -q -O /dev/null -S http://localhost/ 2>&1 | grep -c 'HTTP/')" -ge 1 ] && break
  sleep 1
done
{ docker logs "$NAME-nginx" 2>&1; cat "$OUT/logs/error.log"; } | grep -a 'rules loaded' | tail -1 | sed 's/^.*\] //' || true
ftw check -d /tests/regression/tests > "$OUT/ftw-check.log" 2>&1 || { cat "$OUT/ftw-check.log"; exit 1; }
start=$(date +%s)
set +e
# shellcheck disable=SC2086  # FTW_ARGS is a word list by design
ftw run -d /tests/regression/tests --log-file /logs/error.log \
  --overrides /tests/regression/nginx-overrides.yaml --show-failures-only ${FTW_ARGS:-} > "$OUT/ftw.log" 2>&1
rc=$?
set -e
# every test ran: a test file go-ftw cannot read must not shrink the suite unnoticed (go-ftw before 2.6.0 skipped
# such files silently); without FTW_ARGS the total must be the number of tests in the test files: the items of
# each file's top-level "tests:" list (a test may start "- # comment" with test_id on the next line, so counting
# "- test_id:" lines misses some; a file that is all comments has none). CRS v4.31.0: 5328 in 336 files.
expected="$(python3 -I - "$OUT/crs/tests/regression/tests" <<'COUNT'
import os, re, sys
n = 0
for dp, _, fs in os.walk(sys.argv[1]):
    for f in fs:
        if not f.endswith((".yaml", ".yml")):
            continue
        lines = open(os.path.join(dp, f), encoding="utf-8").read().splitlines()
        if "tests:" not in lines:
            continue
        indent = None
        for line in lines[lines.index("tests:") + 1:]:
            if not line.strip() or line.lstrip().startswith("#"):
                continue
            if not line[0].isspace():
                break
            m = re.match(r"^( +)-(\s|$)", line)
            if indent is None:
                if not m:
                    break
                indent = m.group(1)
            if m and m.group(1) == indent:
                n += 1
print(n)
COUNT
)"
ran="$(sed 's/\x1b\[[0-9;]*m//g' "$OUT/ftw.log" | grep -aoE 'run [0-9]+ total tests' | grep -oE '[0-9]+' | tail -1)"
# CRS's nginx overrides (tests/regression/nginx-overrides.yaml) change the expected result of tests for nginx (a
# status nginx answers itself, a request it refuses before ModSecurity sees it): each is a test that no longer checks
# its rule as written. Their number is recorded; a CRS update that adds some is a warning to read the new reasons,
# then raise OVERRIDES_KNOWN. CRS v4.32.0: 21 entries, 59 tests.
OVERRIDES_KNOWN=59
read -r ovr_entries ovr_tests < <(python3 -I - "$OUT/crs/tests/regression/nginx-overrides.yaml" <<'OVR' || echo "? ?"
import re, sys
text = open(sys.argv[1], encoding="utf-8").read()
lists = re.findall(r"^\s*test_ids:\s*\[([^\]]*)\]", text, re.M)
if len(lists) != len(re.findall(r"^\s*test_ids:", text, re.M)):
    sys.exit("a test_ids list that is not written on one line: count it by hand")
print(len(re.findall(r"^\s*- rule_id:", text, re.M)), sum(len(re.findall(r"\d+", m)) for m in lists))
OVR
)
ovr_line="CRS's nginx overrides: $ovr_entries entries, $ovr_tests tests (known: $OVERRIDES_KNOWN)"
if [ "$ovr_tests" = "?" ]; then
  ovr_warn="the nginx overrides could not be counted"
elif [ "$ovr_tests" -gt "$OVERRIDES_KNOWN" ]; then
  ovr_warn="CRS's nginx overrides grew from $OVERRIDES_KNOWN to $ovr_tests tests: read the new entries' reasons in tests/regression/nginx-overrides.yaml, then raise OVERRIDES_KNOWN"
elif [ "$ovr_tests" -lt "$OVERRIDES_KNOWN" ]; then
  ovr_line="$ovr_line; fewer than known: lower OVERRIDES_KNOWN to $ovr_tests"
fi
if [ -n "${ovr_warn:-}" ] && [ -n "${GITHUB_ACTIONS:-}" ]; then echo "::warning title=CRS nginx overrides::$ovr_warn"; fi
if [ -z "${FTW_ARGS:-}" ] && [ "${ran:-0}" != "$expected" ]; then
  echo "ERROR: go-ftw ran ${ran:-no} tests, the test files have $expected" >&2; rc=1
fi
{
  echo "image=$IMAGE commit=${COMMIT:0:8} crs=$CRS_VERSION ($CRS_COMMIT) go-ftw=$FTW_VERSION tests=${ran:-?}/$expected prod-limits=$PROD_LIMITS${EXTRA_MODSEC:+ extra='$EXTRA_MODSEC'} ftw-exit=$rc time=$(( $(date +%s) - start ))s"
  sed 's/\x1b\[[0-9;]*m//g' "$OUT/ftw.log" | grep -aiE 'run [0-9]+ total tests|skipped|passed|failed|ignored|forced' | tail -8 || true
  echo "PCRE limit errors in the error log: $(grep -ac 'PCRE limits exceeded\|MSC_PCRE_LIMITS_EXCEEDED' "$OUT/logs/error.log" || true)"
  echo "$ovr_line"
  [ -z "${ovr_warn:-}" ] || echo "WARNING: $ovr_warn"
} | tee "$OUT/summary.txt"
exit "$rc"
}
