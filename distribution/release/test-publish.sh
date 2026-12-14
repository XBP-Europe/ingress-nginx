#!/usr/bin/env bash
# Tests of the release's publication (publish.sh, with stage.sh, gate.sh, record.py and chart.sh as release.yml
# chains them; plan §7 steps 1-5, 7) against a local registry (registry:2.8.3, pinned by digest, 127.0.0.1
# only) with a throwaway cosign key and this commit's chart. Two releases of throwaway builds are staged,
# gated, recorded and their charts attested, then:
#   - publishing 16 copies controller, base, certgen and the chart with their signatures and attestations,
#     tags them (release, descriptive, base, certgen, chart version), and they verify at the public paths;
#     the moving tag is on 16;
#   - publishing 16 again changes nothing;
#   - publishing 17, which reuses 16's certgen, moves only the moving tag; 16's tags stay;
#   - publishing 16 again after 17 (a recovery) leaves the moving tag on 17;
#   - nothing is copied or tagged for a release whose gate or chart attestation does not hold on the staged
#     digests: a record for 16 with 17's digests, a release 18 without a chart attestation;
#   - the release manifest of 17 (manifest.py, the GitHub Release asset) names its public digests, chart and gate,
#     and its Sigstore bundle (cosign sign-blob, as github-release.sh) verifies, and not for another file;
#   - the mirror (distribution/mirror/mirror.sh) of 16 and 17 into another path: copied, tagged, verified,
#     a mirror record each; again: nothing to do; a withdrawn release is not mirrored; a tag that the mirror
#     has on another digest fails that release and writes no mirror record.
#
#   distribution/release/test-publish.sh      tools into distribution/release/work/bin and distribution/smoke/bin
#
# Exit 0 when every case passes. Log: distribution/release/work/test-publish-<time>.log.
{  # parsed as a whole before it runs: bash reads a script while executing it, and editing a running
   # script made it execute shifted code
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(git -C "$HERE" rev-parse --show-toplevel)"
REGISTRY_IMAGE=registry:3.1.3@sha256:29172d09b5bc18e830ee72cb587f969766f6305b479daacab52575e1bbc27469
WORK="$HERE/work"; mkdir -p "$WORK"
LOG="$WORK/test-publish-$(date -u +%Y%m%dT%H%M%S).log"
"$HERE/../registry/fetch-tools.sh" "$WORK/bin" >/dev/null
"$HERE/../smoke/fetch-tools.sh" "$HERE/../smoke/bin" >/dev/null
export PATH="$WORK/bin:$HERE/../smoke/bin:$PATH" REGISTRY_PLAIN_HTTP=1 COSIGN_PASSWORD=""
COMMIT="$(git -C "$REPO" rev-parse HEAD)"
export GITHUB_SERVER_URL=https://github.com GITHUB_REPOSITORY=XBP-Europe/ingress-nginx GITHUB_REF=refs/heads/main \
  GITHUB_SHA="$COMMIT" GITHUB_EVENT_NAME=workflow_dispatch GITHUB_REPOSITORY_ID=11 GITHUB_REPOSITORY_OWNER_ID=22 \
  RUNNER_ENVIRONMENT=github-hosted GITHUB_RUN_ID=33 GITHUB_RUN_ATTEMPT=1
T="$(mktemp -d -p "$WORK" publish-test-XXXXXX)"; NAME="xbp-publish-test-$$"
# shellcheck disable=SC2317  # called by the trap
cleanup() { docker rm -f "$NAME" >/dev/null 2>&1 || true; rm -rf "$T"; }
trap cleanup EXIT
docker run -d --name "$NAME" -p 127.0.0.1::5000 "$REGISTRY_IMAGE" >/dev/null
PORT="$(docker port "$NAME" 5000/tcp | head -1 | sed 's/.*://')"
H="localhost:$PORT"
for _ in $(seq 1 30); do curl -fsS "http://$H/v2/" >/dev/null 2>&1 && break; sleep 1; done
curl -fsS "http://$H/v2/" >/dev/null || { echo "the test registry did not start" >&2; exit 1; }

STAGE="$HERE/stage.sh"; GATE="$HERE/gate.sh"; CH="$HERE/chart.sh"; PUB="$HERE/publish.sh"; REG="$HERE/../registry/registry.sh"
pass=0; fail=0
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
cosign generate-key-pair >/dev/null 2>&1; cosign signing-config create --out sc.json >/dev/null 2>&1
export SIGN_KEY="$T/cosign.key" SIGNING_CONFIG="$T/sc.json" VERIFY_KEY="$T/cosign.pub"
echo '{"bomFormat":"CycloneDX","specVersion":"1.6","components":[]}' > sbom.json
S="$H/staging"; P="$H/xbp-europe/ingress-nginx"; C="$H/xbp-europe/charts"
VER="$(git -C "$REPO" show "$COMMIT:TAG" | tr -d '[:space:]')"; SHORT="${COMMIT:0:8}"

image() { # REPO TAG ARCH [COMMIT] -> the digest of a throwaway linux/ARCH image
  local label=(); [ -z "${4:-}" ] || label=(--label "org.opencontainers.image.revision=$4" --label "org.opencontainers.image.version=$VER-xbp.g${4:0:8}")
  echo "$1 $2 $3 $RANDOM" > p; tar -cf l.tar p
  crane append --insecure -f l.tar -t "$1:$2" >/dev/null 2>&1
  crane mutate --insecure "$1:$2" --set-platform "linux/$3" "${label[@]}" -t "$1:$2" >/dev/null 2>&1
  crane digest --insecure "$1:$2"
}
release() { # NAME CERTGEN(build|reuse) N -> NAME/record.json, NAME/chart-ref, NAME/chart-version: staged, gated, chart attested
  local d="$T/$1" a b c cg cgs=() ci bi gi ds
  mkdir -p "$d"
  for a in amd64 arm64; do
    c="$(image "$S/controller" "$VER-xbp.g$SHORT-$a" "$a" "$COMMIT")"; b="$(image "$S/nginx" "v2.2.26-xbp.g$SHORT-$a" "$a")"
    jq -n --arg a "$a" --arg co "$COMMIT" --arg s "$S" --arg c "$c" --arg b "$b" --arg v "$VER" --arg sh "$SHORT" '{
      commit: $co, controller_version: $v, release_tag: ($v + "-xbp.g" + $sh), arch: $a,
      controller: {repository: ($s + "/controller"), digest: $c}, base: {repository: ($s + "/nginx"), digest: $b, version: "v2.2.26"},
      go_image: ("golang:1.26.11-alpine3.23@sha256:" + ("c" * 64)), versions: {nginx: "1.31.10", modsecurity: "3.0.17", go: "1.26.11"},
      geoip: {release: "2026-12", url: "https://download.db-ip.com/x.mmdb.gz", sha256: ("d" * 64)}}' > "$d/build-$a.json"
    if [ "$2" = build ]; then
      cg="$(image "$S/kube-webhook-certgen" "v1.6.9-p12345678-$a" "$a" "$COMMIT")"
      jq -n --arg a "$a" --arg co "$COMMIT" --arg s "$S" --arg cg "$cg" '{kind: "certgen", commit: $co, version: "v1.6.9",
        tag: "v1.6.9-p12345678", arch: $a, certgen: {repository: ($s + "/kube-webhook-certgen"), digest: $cg},
        go_image: ("golang:1.26.11-alpine3.23@sha256:" + ("c" * 64)), base_image: ("gcr.io/distroless/static:nonroot@sha256:" + ("e" * 64))}' \
        > "$d/cg-$a.json"
      cgs+=("$d/cg-$a.json")
    fi
  done
  mapfile -t ds < <(jq -r .controller.digest "$d"/build-*.json); ci="$("$STAGE" index "$S/controller" "$VER-xbp.g$SHORT" "${ds[@]}")"
  mapfile -t ds < <(jq -r .base.digest "$d"/build-*.json); bi="$("$STAGE" index "$S/nginx" "v2.2.26-xbp.g$SHORT" "${ds[@]}")"
  "$STAGE" record "$ci" "$bi" "$d"/build-*.json > "$d/staged.json"
  for a in amd64 arm64; do
    for k in controller base; do
      "$HERE/provenance.py" "$k" "$d/build-$a.json" .github/workflows/release.yml > "$d/prov-$k-$a.json"
    done
    "$STAGE" attest "$S/controller" "$(jq -r .controller.digest "$d/build-$a.json")" sbom.json "$d/prov-controller-$a.json"
    "$STAGE" attest "$S/nginx" "$(jq -r .base.digest "$d/build-$a.json")" sbom.json "$d/prov-base-$a.json"
  done
  "$STAGE" sign "$S/controller" "$ci"; "$STAGE" sign "$S/nginx" "$bi"
  if [ "$2" = build ]; then
    mapfile -t ds < <(jq -r .certgen.digest "${cgs[@]}"); gi="$("$STAGE" index "$S/kube-webhook-certgen" v1.6.9-p12345678 "${ds[@]}")"
    for a in amd64 arm64; do
      "$HERE/provenance.py" certgen "$d/cg-$a.json" .github/workflows/release.yml > "$d/prov-cg-$a.json"
      "$STAGE" attest "$S/kube-webhook-certgen" "$(jq -r .certgen.digest "$d/cg-$a.json")" sbom.json "$d/prov-cg-$a.json"
    done
    "$STAGE" sign "$S/kube-webhook-certgen" "$gi"
    "$STAGE" certgen "$gi" "${cgs[@]}" > "$d/cg.json"
  else
    "$STAGE" certgen-reuse "$P/kube-webhook-certgen" v1.6.9-p12345678 > "$d/cg.json"
  fi
  jq --slurpfile c "$d/cg.json" '.certgen = $c[0]' "$d/staged.json" > "$d/staged-cg.json"
  "$GATE" predicate "$d/staged-cg.json" build=success smoke=success suites=success > "$d/gate.json"
  "$HERE/record.py" build "$d/staged-cg.json" "$d/gate.json" "$("$GATE" attest "$S/controller" "$ci" "$d/gate.json")" \
    "$("$CH" input-hash "$COMMIT")" > "$d/record.json"
  "$CH" build "$d/record.json" "$3" "$P" "$d/chart" > "$d/chart-dir"
  "$CH" version "$COMMIT" "$3" > "$d/chart-version"
  echo "$S/charts/ingress-nginx@$("$CH" push "$(cat "$d/chart-dir")" "$S/charts")" > "$d/chart-ref"
  mapfile -t ds < <("$CH" images "$(cat "$d/chart-dir")")
  "$GATE" chart-predicate "$3" "$d/record.json" "$S/charts/ingress-nginx" "$(cat "$d/chart-version")" \
    "$(cut -d@ -f2 "$d/chart-ref")" "${ds[@]}" > "$d/chart.json"
  "$GATE" chart-attest "$S/controller" "$ci" "$d/chart.json" >/dev/null
}
publish() { "$PUB" "$T/$1/record.json" "$2" "$(cat "$T/$1/chart-ref")" "$(cat "$T/$1/chart-version")" "$P" "$C"; }
tag_is() { [ "$(crane --insecure digest "$1")" = "$2" ]; }   # REF DIGEST

release a build 16 >> "$LOG" 2>&1
A="$(jq -r .index_digest "$T/a/record.json")"; AV="$(cat "$T/a/chart-version")"
case_ "publishing 16" expect-ok publish a 16
case_ "the release tag and the descriptive tag are on the controller index" expect-ok sh -c \
  "[ \"\$(crane --insecure digest '$P/controller:$VER-xbp.16')\" = '$A' ] &&
   [ \"\$(crane --insecure digest '$P/controller:$VER-xbp.16-nginx-1.31.10-modsec-3.0.17-go-1.26.11')\" = '$A' ]"
case_ "the base, certgen and chart tags" expect-ok sh -c \
  "[ \"\$(crane --insecure digest '$P/nginx:v2.2.26-xbp.16')\" = '$(jq -r .base.index_digest "$T/a/record.json")' ] &&
   [ \"\$(crane --insecure digest '$P/kube-webhook-certgen:v1.6.9-p12345678')\" = '$(jq -r .certgen.index_digest "$T/a/record.json")' ] &&
   [ \"\$(crane --insecure digest '$C/ingress-nginx:$AV')\" = '$(cut -d@ -f2 "$T/a/chart-ref")' ]"
case_ "the moving tag is on 16" expect-ok tag_is "$P/controller:$VER" "$A"
case_ "the public controller verifies, with its gate attestation" expect-ok sh -c "'$REG' verify '$P/controller' '$A' && '$GATE' verify '$P/controller' '$A' >/dev/null"
before="$(crane --insecure ls "$P/controller" | sort | tr '\n' ' ')"
case_ "publishing 16 again changes no tag" expect-ok sh -c "
  '$PUB' '$T/a/record.json' 16 '$(cat "$T/a/chart-ref")' '$AV' '$P' '$C' >/dev/null &&
  [ \"\$(crane --insecure ls '$P/controller' | sort | tr '\n' ' ')\" = '$before' ]"

release b reuse 17 >> "$LOG" 2>&1
B="$(jq -r .index_digest "$T/b/record.json")"
case_ "17 reuses 16's certgen" expect-ok jq -e '.certgen.published_by_this_release == false' "$T/b/record.json"
case_ "publishing 17" expect-ok publish b 17
case_ "the moving tag moves to 17" expect-ok tag_is "$P/controller:$VER" "$B"
case_ "16's tags stay" expect-ok tag_is "$P/controller:$VER-xbp.16" "$A"
case_ "recovering 16 after 17" expect-ok publish a 16
case_ "the moving tag stays on 17" expect-ok tag_is "$P/controller:$VER" "$B"
jq --arg b "$B" --argjson p "$(jq .platform_digests "$T/b/record.json")" '.index_digest = $b | .platform_digests = $p' \
  "$T/a/record.json" > "$T/a/record-other.json"
case_ "a record for 16 with 17's digests is refused: no chart attestation of 16 on them" expect-fail \
  "$PUB" "$T/a/record-other.json" 16 "$(cat "$T/b/chart-ref")" "$AV" "$P" "$C"
case_ "a release without its chart attestation is refused" expect-fail \
  "$PUB" "$T/b/record.json" 18 "$(cat "$T/b/chart-ref")" "$(cat "$T/b/chart-version")" "$P" "$C"
case_ "and nothing of it was tagged" expect-fail crane --insecure digest "$P/controller:$VER-xbp.18"

# the release manifest, the GitHub Release asset: 17's, signed as a blob (github-release.sh signs it keyless)
MF="$T/release-17.json"; BD="$(cut -d@ -f2 "$T/b/chart-ref")"
case_ "the release manifest names 17's public digests, its chart and its gate" expect-ok sh -c "
  '$HERE/manifest.py' '$T/b/record.json' 17 'controller-$VER-xbp.17' \"\$(cat '$T/b/chart-version')\" '$BD' '$P' '$C' > '$MF' &&
  jq -e --arg b '$B' --arg d '$BD' --arg r '$P/controller:$VER-xbp.17' '
    .release == 17 and .images.controller.reference == \$r and .images.controller.index_digest == \$b
    and .chart.digest == \$d and (.gate.checks | length) == 3 and .record.index_digest == \$b' '$MF'"
case_ "a manifest with a chart that is no digest is refused" expect-fail \
  "$HERE/manifest.py" "$T/b/record.json" 17 "controller-$VER-xbp.17" "$(cat "$T/b/chart-version")" latest "$P" "$C"
case_ "the manifest's Sigstore bundle verifies, and not for another file" expect-ok sh -c "
  cosign sign-blob --yes --key '$SIGN_KEY' --signing-config '$SIGNING_CONFIG' --bundle '$MF.sigstore.json' '$MF' >/dev/null 2>&1 &&
  cosign verify-blob --key '$VERIFY_KEY' --insecure-ignore-tlog --bundle '$MF.sigstore.json' '$MF' >/dev/null 2>&1 &&
  jq '.release = 16' '$MF' > '$MF.other' &&
  ! cosign verify-blob --key '$VERIFY_KEY' --insecure-ignore-tlog --bundle '$MF.sigstore.json' '$MF.other' >/dev/null 2>&1"

# the mirror: the release tags and records in a throwaway remote, the published releases mirrored to M
RM="$T/remote.git"; git init -q --bare "$RM"; git init -q "$T/rs"
git -C "$T/rs" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m releases
git -C "$T/rs" push -q "$RM" HEAD:refs/heads/main
tagrel() { # NAME N: xbp-rev/<N> with the release's record, and its release tag
  git -C "$T/rs" -c user.name=t -c user.email=t@example.invalid tag -a "xbp-rev/$2" -F "$T/$1/record.json"
  git -C "$T/rs" -c user.name=t -c user.email=t@example.invalid tag -a "controller-$VER-xbp.$2" -m published
  git -C "$T/rs" push -q "$RM" "refs/tags/xbp-rev/$2" "refs/tags/controller-$VER-xbp.$2"
}
tagrel a 16; tagrel b 17
M="$H/mirror/ghcr/xbp-europe/ingress-nginx"; MC="$H/mirror/helmcharts"
MIRROR="$HERE/../mirror/mirror.sh"
case_ "the mirror copies, tags and verifies 16 and 17" expect-ok sh -c "
  '$MIRROR' '$RM' '$P' '$C' '$M' '$MC' &&
  [ \"\$(crane --insecure digest '$M/controller:$VER-xbp.16')\" = '$A' ] && [ \"\$(crane --insecure digest '$M/controller:$VER-xbp.17')\" = '$B' ] &&
  crane --insecure digest '$M/kube-webhook-certgen:v1.6.9-p12345678' >/dev/null &&
  crane --insecure digest '$MC/ingress-nginx:$AV' >/dev/null &&
  crane --insecure digest '$M/mirror-record:xbp.16' >/dev/null && crane --insecure digest '$M/mirror-record:xbp.17' >/dev/null"
case_ "the mirrored controller verifies there, with its gate attestation" expect-ok sh -c "'$REG' verify '$M/controller' '$A' && '$GATE' verify '$M/controller' '$A' >/dev/null"
case_ "mirroring again: nothing to do" expect-ok sh -c "'$MIRROR' '$RM' '$P' '$C' '$M' '$MC' | grep -q 'release 17: mirrored$'"
# release 18: published to ghcr as the tags say, but withdrawn
git -C "$T/rs" -c user.name=t -c user.email=t@example.invalid tag -a "xbp-rev/18" -F "$T/b/record.json"
git -C "$T/rs" -c user.name=t -c user.email=t@example.invalid tag -a "controller-$VER-xbp.18" -m published
git -C "$T/rs" -c user.name=t -c user.email=t@example.invalid tag -a "xbp-withdrawn/18" -m "test"
git -C "$T/rs" push -q "$RM" --tags
case_ "a withdrawn release is not mirrored" expect-ok sh -c "'$MIRROR' '$RM' '$P' '$C' '$M' '$MC' && ! crane --insecure digest '$M/mirror-record:xbp.18' 2>/dev/null"
# release 19 (17's digests, with a chart attestation of 19 made here), but the mirror has its tag on 16's digest
git -C "$T/rs" -c user.name=t -c user.email=t@example.invalid tag -a "xbp-rev/19" -F "$T/b/record.json"
git -C "$T/rs" -c user.name=t -c user.email=t@example.invalid tag -a "controller-$VER-xbp.19" -m published
git -C "$T/rs" push -q "$RM" --tags
"$GATE" chart-predicate 19 "$T/b/record.json" "$S/charts/ingress-nginx" "$(cat "$T/b/chart-version")" \
  "$(cut -d@ -f2 "$T/b/chart-ref")" placeholder > "$T/chart-19.json" 2>>"$LOG"
"$GATE" chart-attest "$P/controller" "$B" "$T/chart-19.json" >> "$LOG" 2>&1
crane --insecure tag "$M/controller@$A" "$VER-xbp.19" >/dev/null 2>&1
case_ "a mirror tag on another digest fails the release, and no mirror record is written" expect-ok sh -c "
  ! '$MIRROR' '$RM' '$P' '$C' '$M' '$MC' && ! crane --insecure digest '$M/mirror-record:xbp.19' 2>/dev/null"

echo "$pass of $((pass + fail)) cases pass (log: $LOG)"
[ "$fail" = 0 ]
exit
}
