#!/usr/bin/env bash
# Tests of the release chart (chart.sh, gate.sh chart-*; plan §6, §7 step 4) on this commit's chart, against a
# local registry (registry:2.8.3, pinned by digest, 127.0.0.1 only) with the pinned helm of smoke/fetch-tools.sh
# and a throwaway cosign key (no transparency log):
#   - the input hash and the release version of the commit's chart;
#   - the release chart: its version, appVersion, and exactly the record's controller and certgen by digest;
#     a missing or extra image fails; it renders as the dev chart but for version, appVersion and images, and a
#     changed value does not;
#   - pushed by digest; a push that fails once is tried again, one that keeps failing fails; ordering against
#     the published versions: the first release, above them, not below;
#   - the chart attestation on the controller index: verified for its N, not for another N or another key, and
#     refused for another index.
#
#   distribution/release/test-chart.sh        tools into distribution/release/work/bin and distribution/smoke/bin
#
# Exit 0 when every case passes. Log: distribution/release/work/test-chart-<time>.log.
{  # parsed as a whole before it runs: bash reads a script while executing it, and editing a running
   # script made it execute shifted code
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(git -C "$HERE" rev-parse --show-toplevel)"
REGISTRY_IMAGE=registry:3.1.5@sha256:4462e9291b968e7103f505f94c7613450e6939a5e74809470b3984353f116e8e
WORK="$HERE/work"; mkdir -p "$WORK"
LOG="$WORK/test-chart-$(date -u +%Y%m%dT%H%M%S).log"
"$HERE/../registry/fetch-tools.sh" "$WORK/bin" >/dev/null
"$HERE/../smoke/fetch-tools.sh" "$HERE/../smoke/bin" >/dev/null
export PATH="$WORK/bin:$HERE/../smoke/bin:$PATH" REGISTRY_PLAIN_HTTP=1 COSIGN_PASSWORD=""
export GITHUB_SERVER_URL=https://github.com GITHUB_REPOSITORY=XBP-Europe/ingress-nginx GITHUB_RUN_ID=33 GITHUB_RUN_ATTEMPT=2
# build-chart.sh runs yq in a container that must read the output: a directory under the repository
T="$(mktemp -d -p "$WORK" chart-test-XXXXXX)"; NAME="xbp-chart-test-$$"
# shellcheck disable=SC2317  # called by the trap
cleanup() { docker rm -f "$NAME" >/dev/null 2>&1 || true; rm -rf "$T"; }
trap cleanup EXIT
docker run -d --name "$NAME" -p 127.0.0.1::5000 "$REGISTRY_IMAGE" >/dev/null
PORT="$(docker port "$NAME" 5000/tcp | head -1 | sed 's/.*://')"
H="localhost:$PORT"
for _ in $(seq 1 30); do curl -fsS "http://$H/v2/" >/dev/null 2>&1 && break; sleep 1; done
curl -fsS "http://$H/v2/" >/dev/null || { echo "the test registry did not start" >&2; exit 1; }

CH="$HERE/chart.sh"; GATE="$HERE/gate.sh"; pass=0; fail=0
case_() { # NAME expect-ok|expect-fail COMMAND...
  local name="$1" want="$2" rc=0; shift 2
  { echo "== $name"; "$@"; } >> "$LOG" 2>&1 || rc=$?
  if { [ "$want" = expect-ok ] && [ "$rc" = 0 ]; } || { [ "$want" = expect-fail ] && [ "$rc" = 1 ]; }; then
    pass=$((pass + 1)); echo "ok    $name"
  else
    fail=$((fail + 1)); echo "FAIL  $name (exit $rc)"
  fi
}
cd "$T"
cosign generate-key-pair >/dev/null 2>&1; cosign generate-key-pair --output-key-prefix other >/dev/null 2>&1
cosign signing-config create --out sc.json >/dev/null 2>&1
export SIGN_KEY="$T/cosign.key" SIGNING_CONFIG="$T/sc.json"
COMMIT="$(git -C "$REPO" rev-parse HEAD)"
UP="$(git -C "$REPO" show "$COMMIT:charts/ingress-nginx/Chart.yaml" | sed -n 's/^version: //p')"
VER="$(git -C "$REPO" show "$COMMIT:TAG" | tr -d '[:space:]')"

# a throwaway two-platform controller index, the subject of the chart attestation
S="$H/staging/controller"
for a in amd64 arm64; do
  echo "$a" > p; tar -cf l.tar p
  crane append --insecure -f l.tar -t "$S:t-$a" >/dev/null 2>&1
  crane mutate --insecure "$S:t-$a" --set-platform "linux/$a" -t "$S:t-$a" >/dev/null 2>&1
done
crane index append --insecure -m "$S:t-amd64" -m "$S:t-arm64" -t "$S:t" >/dev/null 2>&1
CI="$(crane digest --insecure "$S:t")"; BI="$(crane digest --insecure "$S:t-amd64")"
CG="sha256:$(printf 'c%.0s' {1..64})"
jq -n --arg c "$COMMIT" --arg v "$VER" --arg i "$CI" --arg g "$CG" '{source_commit: $c, controller_version: $v,
  index_digest: $i, certgen: {tag: "v1.6.9-pc3a741e4", index_digest: $g}}' > record.json
P=ghcr.io/xbp-europe/ingress-nginx
CTRL="$P/controller:$VER-xbp.16@$CI"; CERT="$P/kube-webhook-certgen:v1.6.9-pc3a741e4@$CG"

case_ "the input hash is 16 hex and stable" expect-ok sh -c \
  "h=\$('$CH' input-hash HEAD) && echo \$h | grep -qxE '[0-9a-f]{16}' && [ \"\$('$CH' input-hash '$COMMIT')\" = \$h ]"
case_ "release 16 of chart $UP: patch x 1000 + 16" expect-ok sh -c \
  "[ \"\$('$CH' version HEAD 16)\" = '$(python3 -I -c 'import sys; a,b,c = sys.argv[1].split("."); print(f"{a}.{b}.{int(c)*1000+16}")' "$UP")' ]"
REL="$("$CH" build record.json 16 "$P" "$T/rel" 2>>"$LOG")"
case_ "the release chart: version, appVersion v<version>-xbp.16" expect-ok sh -c \
  "grep -qx \"version: \$('$CH' version HEAD 16)\" '$REL/Chart.yaml' && grep -qx 'appVersion: $VER-xbp.16' '$REL/Chart.yaml'"
case_ "it renders exactly the record's controller and certgen, by digest" expect-ok "$CH" check-images "$REL" "$CTRL" "$CERT"
case_ "an image it renders but the record lacks fails" expect-fail "$CH" check-images "$REL" "$CTRL"
case_ "an image the record has but the chart does not render fails" expect-fail "$CH" check-images "$REL" "$CTRL" "$CERT" "$P/other@$CG"
"$REPO/distribution/chart/build-chart.sh" --out "$T/dev" --commit HEAD >> "$LOG" 2>&1
case_ "it renders as the dev chart, but for version, appVersion and images" expect-ok "$CH" check-render "$T/dev/ingress-nginx" "$REL"
cp -R "$REL" "$T/changed"; python3 -I -c 'import sys; p = sys.argv[1]; s = open(p).read(); a = "\n  replicaCount: 1\n"
assert a in s; open(p, "w").write(s.replace(a, "\n  replicaCount: 3\n", 1))' "$T/changed/values.yaml"
case_ "a changed value renders differently" expect-fail "$CH" check-render "$T/dev/ingress-nginx" "$T/changed"

case_ "the first release: no published chart to sort above" expect-ok "$CH" check-order "$("$CH" version HEAD 16)" "$H/charts/ingress-nginx"
"$CH" build record.json 15 "$P" "$T/rel15" >> "$LOG" 2>&1
"$CH" push "$T/rel15/ingress-nginx" "$H/charts" >> "$LOG" 2>&1
D16="$("$CH" push "$REL" "$H/staging/charts" 2>>"$LOG")"
case_ "the pushed chart is that digest" expect-ok sh -c "[ \"\$(crane digest --insecure '$H/staging/charts/ingress-nginx:$("$CH" version HEAD 16)')\" = '$D16' ]"
# a helm that fails the first push (ghcr.io failed release 24's first chart push), and one that always fails
REAL_HELM="$(command -v helm)"; mkdir -p "$T/helm-once" "$T/helm-never"
# shellcheck disable=SC2016  # "$1" and "$@" belong to the written script
printf '#!/usr/bin/env bash\nif [ "$1" = push ] && [ ! -e %q ]; then touch %q; echo "Error: failed to perform \\"Tag\\" on destination" >&2; exit 1; fi\nexec %q "$@"\n' \
  "$T/push-failed" "$T/push-failed" "$REAL_HELM" > "$T/helm-once/helm"
# shellcheck disable=SC2016
printf '#!/usr/bin/env bash\nif [ "$1" = push ]; then echo "Error: unavailable" >&2; exit 1; fi\nexec %q "$@"\n' "$REAL_HELM" > "$T/helm-never/helm"
chmod +x "$T/helm-once/helm" "$T/helm-never/helm"
# shellcheck disable=SC2317  # called by case_
retried_push() {
  local d
  d="$(PATH="$T/helm-once:$PATH" PUSH_RETRY_SECONDS=0 "$CH" push "$REL" "$H/retry/charts")" || return 1
  [ -e "$T/push-failed" ] || { echo "the first push did not fail"; return 1; }
  [ "$(crane digest --insecure "$H/retry/charts/ingress-nginx:$("$CH" version HEAD 16)")" = "$d" ]
}
case_ "a push that fails once is tried again" expect-ok retried_push
case_ "a push that keeps failing fails" expect-fail env PATH="$T/helm-never:$PATH" PUSH_ATTEMPTS=2 PUSH_RETRY_SECONDS=0 "$CH" push "$REL" "$H/never/charts"
case_ "16 sorts above the published 15" expect-ok "$CH" check-order "$("$CH" version HEAD 16)" "$H/charts/ingress-nginx"
case_ "14 does not" expect-fail "$CH" check-order "$("$CH" version HEAD 14)" "$H/charts/ingress-nginx"
# a signature's tag where the registry has no referrers API (ghcr.io; release 17's first chart check met it)
crane tag --insecure "$H/charts/ingress-nginx:$("$CH" version HEAD 15)" "sha256-$(printf '%064d' 0)" >> "$LOG" 2>&1
crane tag --insecure "$H/charts/ingress-nginx:$("$CH" version HEAD 15)" "sha256-$(printf '%064d' 0).sig" >> "$LOG" 2>&1
case_ "a signature's sha256-<digest> tag is no version" expect-ok "$CH" check-order "$("$CH" version HEAD 16)" "$H/charts/ingress-nginx"
crane tag --insecure "$H/charts/ingress-nginx:$("$CH" version HEAD 15)" latest >> "$LOG" 2>&1
case_ "any other tag that is no version is refused" expect-fail "$CH" check-order "$("$CH" version HEAD 16)" "$H/charts/ingress-nginx"

"$GATE" chart-predicate 16 record.json "$H/staging/charts/ingress-nginx" "$("$CH" version HEAD 16)" "$D16" "$CTRL" "$CERT" > chart.json 2>>"$LOG"
case_ "a chart predicate is attested on its record's index only" expect-fail "$GATE" chart-attest "$S" "$BI" chart.json
case_ "the chart attestation, found by its digest" expect-ok sh -c "'$GATE' chart-attest '$S' '$CI' chart.json | grep -qxE 'sha256:[0-9a-f]{64}'"
case_ "it verifies for release 16, with the chart's digest" expect-ok sh -c \
  "VERIFY_KEY=cosign.pub '$GATE' chart-verify '$S' '$CI' 16 | jq -e '.chart.digest == \"$D16\" and .n == 16'"
case_ "not for release 17" expect-fail env VERIFY_KEY=cosign.pub "$GATE" chart-verify "$S" "$CI" 17
case_ "not with another key" expect-fail env VERIFY_KEY=other.pub "$GATE" chart-verify "$S" "$CI" 16

echo "$pass of $((pass + fail)) cases pass (log: $LOG)"
[ "$fail" = 0 ]
exit
}
