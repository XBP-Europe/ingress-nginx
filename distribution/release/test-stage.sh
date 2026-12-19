#!/usr/bin/env bash
# Tests of the release's staging (stage.sh, provenance.py; plan §7 step 1) against a local registry
# (registry:2.8.3, pinned by digest, on 127.0.0.1 only; like ghcr.io it has no OCI referrers API). Throwaway
# two-platform controller and base images stand in for the builds, with their build records; staging signs and
# attests with a throwaway cosign key (no transparency log), and then:
#   - the index lists each build's platform manifest with its platform, and the same builds give the same
#     index; two images of one architecture, and an index in place of a platform image, are refused;
#   - the staged index verifies as a release must (registry.sh verify: the signature, and an SBOM and a
#     provenance on each platform), and copies with every referrer; without its signature it does not verify;
#   - the provenance names the builder workflow, the source commit and, for the controller, its base, the Go
#     image and the GeoIP database by digest; a build of another commit than the run's is refused;
#   - the staged record names both indexes and every platform digest; builds of different commits, and an
#     index that is not the builds', make no record;
#   - the gate's local copy of a staged image is that very digest; an architecture the record lacks, and a
#     controller of another commit, are refused;
#   - a gate with a check that did not pass has no predicate; the gate attestation is found by its digest,
#     verifies for its index, and not with another key, not on the base, not for another index;
#   - certgen: a release's own certgen (its builds' index, published_by_this_release) and a published one it
#     reuses (the tag's index and platforms); builds of two tags are refused; its provenance names the
#     source, the Go image and the distroless base, and a controller record is no certgen record.
# Keyless signing (the release workflow's identity) needs GitHub's OIDC token and is not covered here.
# Images the gate cases pull are removed afterwards.
#
#   distribution/release/test-stage.sh        tools from registry/fetch-tools.sh into distribution/release/work/bin
#
# Exit 0 when every case passes. Log: distribution/release/work/test-stage-<time>.log.
{  # parsed as a whole before it runs: bash reads a script while executing it, and editing a running
   # script made it execute shifted code
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REGISTRY_IMAGE=registry:3.1.4@sha256:478f5cb50b0be69cec368703677c25cfc92f69b47dc35ad0d79f797f461f00d2
WORK="$HERE/work"; mkdir -p "$WORK"
LOG="$WORK/test-stage-$(date -u +%Y%m%dT%H%M%S).log"
"$HERE/../registry/fetch-tools.sh" "$WORK/bin" >/dev/null
export PATH="$WORK/bin:$PATH" REGISTRY_PLAIN_HTTP=1 COSIGN_PASSWORD=""
# the GitHub Actions run the provenance describes (the tests set their own, also when they run in Actions)
COMMIT=473215ec8d1e0fa3b0e4c5d6a7b8c9d0e1f2a3b4
export GITHUB_SERVER_URL=https://github.com GITHUB_REPOSITORY=XBP-Europe/ingress-nginx GITHUB_REF=refs/heads/main \
  GITHUB_SHA=$COMMIT GITHUB_EVENT_NAME=workflow_dispatch GITHUB_REPOSITORY_ID=11 GITHUB_REPOSITORY_OWNER_ID=22 \
  RUNNER_ENVIRONMENT=github-hosted GITHUB_RUN_ID=33 GITHUB_RUN_ATTEMPT=2
T="$(mktemp -d)"; NAME="xbp-stage-test-$$"; LOCAL="xbp-stage-test-$$/controller"
# shellcheck disable=SC2317  # called by the trap
cleanup() {
  docker rm -f "$NAME" >/dev/null 2>&1 || true
  docker image ls -q --filter "reference=$LOCAL" --filter "reference=localhost:${PORT:-0}/*/*" | sort -u |
    xargs -r docker rmi -f >/dev/null 2>&1 || true
  rm -rf "$T"
}
trap cleanup EXIT
docker run -d --name "$NAME" -p 127.0.0.1::5000 "$REGISTRY_IMAGE" >/dev/null
PORT="$(docker port "$NAME" 5000/tcp | head -1 | sed 's/.*://')"
H="localhost:$PORT"
for _ in $(seq 1 30); do curl -fsS "http://$H/v2/" >/dev/null 2>&1 && break; sleep 1; done
curl -fsS "http://$H/v2/" >/dev/null || { echo "the test registry did not start" >&2; exit 1; }

STAGE="$HERE/stage.sh"; PROV="$HERE/provenance.py"; REG="$HERE/../registry/registry.sh"; GATE="$HERE/gate.sh"
pass=0; fail=0
cd "$T"
cosign generate-key-pair >/dev/null 2>&1; cosign generate-key-pair --output-key-prefix other >/dev/null 2>&1
cosign signing-config create --out sc.json >/dev/null 2>&1    # no transparency log, no timestamps
export SIGN_KEY=cosign.key SIGNING_CONFIG=sc.json
echo '{"bomFormat":"CycloneDX","specVersion":"1.6","components":[]}' > sbom.cdx.json
cp sbom.cdx.json sbom-base.cdx.json

image() { # REPO TAG ARCH [COMMIT] -> the digest of a throwaway linux/ARCH image (labelled as COMMIT's build)
  local label=()
  [ -z "${4:-}" ] || label=(--label "org.opencontainers.image.revision=$4" --label "org.opencontainers.image.version=v1.15.19-xbp.g${4:0:8}")
  echo "$1 $2 $3" > "payload-$3"; tar -cf "layer-$3.tar" "payload-$3"
  crane append --insecure -f "layer-$3.tar" -t "$1:$2" >/dev/null 2>&1
  crane mutate --insecure "$1:$2" --set-platform "linux/$3" "${label[@]}" -t "$1:$2" >/dev/null 2>&1
  crane digest --insecure "$1:$2"
}
build() { # ARCH COMMIT -> build.json of a throwaway build of COMMIT, as build-ingress-nginx.sh --push writes it
  local c b
  c="$(image "$S" "v1.15.19-xbp.g${2:0:8}-$1" "$1" "$2")"; b="$(image "$SB" "v2.2.26-xbp.g${2:0:8}-$1" "$1")"
  jq -n --arg a "$1" --arg commit "$2" --arg s "$S" --arg sb "$SB" --arg c "$c" --arg b "$b" '{
    commit: $commit, controller_version: "v1.15.19", release_tag: ("v1.15.19-xbp.g" + $commit[0:8]), arch: $a,
    controller: {repository: $s, tag: ("v1.15.19-xbp.g" + $commit[0:8] + "-" + $a), digest: $c},
    base: {repository: $sb, tag: ("v2.2.26-xbp.g" + $commit[0:8] + "-" + $a), digest: $b, version: "v2.2.26"},
    go_image: ("golang:1.26.11-alpine3.23@sha256:" + ("c" * 64)),
    versions: {nginx: "1.31.10", modsecurity: "3.0.17", go: "1.26.11"},
    geoip: {release: "2026-12", url: "https://download.db-ip.com/free/dbip-country-lite-2026-12.mmdb.gz",
            sha256: ("d" * 64)},
    sbom: {controller: "sbom.cdx.json", base: "sbom-base.cdx.json"}}' > "build-$1-${2:0:8}.json"
}
case_() { # NAME expect-ok|expect-fail COMMAND...
  local name="$1" want="$2" rc=0; shift 2
  { echo "== $name"; "$@"; } >> "$LOG" 2>&1 || rc=$?
  if { [ "$want" = expect-ok ] && [ "$rc" = 0 ]; } || { [ "$want" = expect-fail ] && [ "$rc" = 1 ]; }; then
    pass=$((pass + 1)); echo "ok    $name"
  else
    fail=$((fail + 1)); echo "FAIL  $name (exit $rc)"
  fi
}
field() { jq -r "$1" "$2"; }

S="$H/staging/controller"; SB="$H/staging/nginx"; P="$H/ingress-nginx/controller"
build amd64 "$COMMIT"; build arm64 "$COMMIT"; OTHER=0123456789abcdef0123456789abcdef01234567; build arm64 "$OTHER"
CA="$(field .controller.digest build-amd64-473215ec.json)"; CR="$(field .controller.digest build-arm64-473215ec.json)"
BA="$(field .base.digest build-amd64-473215ec.json)"; BR="$(field .base.digest build-arm64-473215ec.json)"

CI="$("$STAGE" index "$S" v1.15.19-xbp.g473215ec "$CA" "$CR" 2>>"$LOG")"
BI="$("$STAGE" index "$SB" v2.2.26-xbp.g473215ec "$BA" "$BR" 2>>"$LOG")"
case_ "the index lists each platform manifest with its platform" expect-ok bash -c \
  "crane manifest --insecure '$S@$CI' | jq -r '.manifests[] | \"\(.digest) \(.platform.architecture)\"' | sort | tee -a /dev/stderr |
   diff - <(printf '%s amd64\n%s arm64\n' '$CA' '$CR' | sort)"
case_ "the same builds give the same index" expect-ok sh -c "[ \"\$('$STAGE' index '$S' again '$CR' '$CA')\" = '$CI' ]"
case_ "two images of one architecture are refused" expect-fail "$STAGE" index "$S" bad "$CA" "$(field .controller.digest build-amd64-473215ec.json)"
case_ "an index in place of a platform image is refused" expect-fail "$STAGE" index "$S" bad "$CI"

for arch in amd64 arm64; do
  for kind in controller base; do
    "$PROV" "$kind" "build-$arch-473215ec.json" .github/workflows/release.yml > "prov-$kind-$arch.json" 2>>"$LOG"
  done
done
case_ "the controller's provenance names the workflow, the commit, its base, the Go image and the GeoIP database" \
  expect-ok jq -e --arg c "$COMMIT" --arg b "${BA#sha256:}" '
    .runDetails.builder.id == "https://github.com/XBP-Europe/ingress-nginx/.github/workflows/release.yml@refs/heads/main"
    and .runDetails.metadata.invocationId == "https://github.com/XBP-Europe/ingress-nginx/actions/runs/33/attempts/2"
    and .buildDefinition.externalParameters.workflow.path == ".github/workflows/release.yml"
    and ([.buildDefinition.resolvedDependencies[].digest] ==
         [{gitCommit: $c}, {sha256: $b}, {sha256: ("c" * 64)}, {sha256: ("d" * 64)}])
    and (.buildDefinition.resolvedDependencies[1].uri | startswith("pkg:oci/nginx@sha256%3A"))' prov-controller-amd64.json
case_ "the base's provenance names the source commit only" expect-ok jq -e --arg c "$COMMIT" \
  '[.buildDefinition.resolvedDependencies[].digest] == [{gitCommit: $c}]' prov-base-arm64.json
case_ "a provenance for a build of another commit is refused" expect-fail "$PROV" controller build-arm64-01234567.json .github/workflows/release.yml

for arch in amd64 arm64; do
  "$STAGE" attest "$S" "$(field .controller.digest "build-$arch-473215ec.json")" sbom.cdx.json "prov-controller-$arch.json" >> "$LOG" 2>&1
  "$STAGE" attest "$SB" "$(field .base.digest "build-$arch-473215ec.json")" sbom-base.cdx.json "prov-base-$arch.json" >> "$LOG" 2>&1
done
case_ "attested but not signed: the index does not verify" expect-fail env VERIFY_KEY=cosign.pub "$REG" verify "$S" "$CI"
"$STAGE" sign "$S" "$CI" >> "$LOG" 2>&1; "$STAGE" sign "$SB" "$BI" >> "$LOG" 2>&1
case_ "the staged controller verifies (signature, SBOM and provenance per platform)" expect-ok env VERIFY_KEY=cosign.pub "$REG" verify "$S" "$CI"
case_ "the staged base verifies" expect-ok env VERIFY_KEY=cosign.pub "$REG" verify "$SB" "$BI"
case_ "signing a platform image instead of the index is refused" expect-fail "$STAGE" sign "$S" "$CA"
case_ "the staged index copies with its 5 referrers" expect-ok \
  sh -c "'$REG' copy '$S' '$P' '$CI' | tee -a /dev/stderr | grep -q '2 platform manifest(s), 5 referrer(s)'"

case_ "the staged record names both indexes and every platform digest" expect-ok sh -c "
  '$STAGE' record '$CI' '$BI' build-amd64-473215ec.json build-arm64-473215ec.json > record.json &&
  jq -e --arg ci '$CI' --arg bi '$BI' --arg ca '$CA' --arg cr '$CR' --arg ba '$BA' --arg br '$BR' --arg c '$COMMIT' '
    .commit == \$c and .release_tag == \"v1.15.19-xbp.g473215ec\" and .controller.index == \$ci
    and .controller.platforms == {amd64: \$ca, arm64: \$cr} and .base.index == \$bi
    and .base.platforms == {amd64: \$ba, arm64: \$br} and .base.version == \"v2.2.26\"
    and .geoip.release == \"2026-12\"' record.json"
jq '.release_tag = "v1.15.19-dev.g473215ec"' build-amd64-473215ec.json > build-amd64-dev.json
jq '.release_tag = "v1.15.19-dev.g473215ec"' build-arm64-473215ec.json > build-arm64-dev.json
case_ "a record of one architecture is refused" expect-fail "$STAGE" record "$CI" "$BI" build-amd64-473215ec.json
case_ "dev builds make no record" expect-fail "$STAGE" record "$CI" "$BI" build-amd64-dev.json build-arm64-dev.json
case_ "builds of different commits make no record" expect-fail "$STAGE" record "$CI" "$BI" build-amd64-473215ec.json build-arm64-01234567.json
CX="$("$STAGE" index "$S" mixed "$CA" "$(field .controller.digest build-arm64-01234567.json)" 2>>"$LOG")"
case_ "an index that is not the builds' makes no record" expect-fail "$STAGE" record "$CX" "$BI" build-amd64-473215ec.json build-arm64-473215ec.json

# the gate (gate.sh) on the staged record
case_ "the gate's copy of a staged image is that very digest" expect-ok sh -c \
  "'$STAGE' pull record.json controller amd64 '$LOCAL:amd64' &&
   docker image inspect -f '{{range .RepoDigests}}{{println .}}{{end}}' '$LOCAL:amd64' | grep -qxF '$S@$CA'"
case_ "an architecture the staged record lacks is refused" expect-fail "$STAGE" pull record.json controller s390x "$LOCAL:s390x"
jq --arg o "$OTHER" '.commit = $o' record.json > record-other.json
case_ "a controller of another commit than the record's is refused" expect-fail "$STAGE" pull record-other.json controller arm64 "$LOCAL:other"
jq '.release_tag = "v1.15.19-xbp.g01234567"' record.json > record-tag.json
case_ "a controller whose build tag is not the record's is refused" expect-fail "$STAGE" pull record-tag.json controller arm64 "$LOCAL:tag"
case_ "a gate with a check that did not pass has no predicate" expect-fail "$GATE" predicate record.json smoke-amd64=success e2e=failure
"$GATE" predicate record.json build-amd64=success build-arm64=success smoke-amd64=success smoke-arm64=success \
  e2e=success crs=success nginx-tests=success > gate.json 2>>"$LOG"
case_ "a gate predicate is attested on its own index only" expect-fail "$GATE" attest "$SB" "$BI" gate.json
case_ "the gate attestation is found by its digest" expect-ok sh -c "
  g=\"\$('$GATE' attest '$S' '$CI' gate.json)\" && echo \"gate attestation \$g\" &&
  '$REG' referrers '$S' '$CI' | grep -qx \"$CI \$g .* https://github.com/XBP-Europe/ingress-nginx/attestation/gate/v1\""
case_ "the gate verifies for its index, with every check" expect-ok sh -c "
  VERIFY_KEY=cosign.pub '$GATE' verify '$S' '$CI' > verified.json &&
  jq -e '.staged.controller.index == \"$CI\" and (.checks | length == 7) and .run == \"https://github.com/XBP-Europe/ingress-nginx/actions/runs/33/attempts/2\"' verified.json"
case_ "the gate does not verify with another key" expect-fail env VERIFY_KEY=other.pub "$GATE" verify "$S" "$CI"
case_ "there is no gate on the base" expect-fail env VERIFY_KEY=cosign.pub "$GATE" verify "$SB" "$BI"
jq --arg i "$CX" '.staged.controller.index = $i' gate.json > gate-other.json
SIGN_KEY=cosign.key SIGNING_CONFIG=sc.json cosign attest --yes --allow-http-registry --key cosign.key \
  --signing-config sc.json --type https://github.com/XBP-Europe/ingress-nginx/attestation/gate/v1 \
  --predicate gate-other.json "$SB@$BI" >> "$LOG" 2>&1 || true
case_ "a signed gate about another index does not count" expect-fail env VERIFY_KEY=cosign.pub "$GATE" verify "$SB" "$BI"

# certgen: built by the release, or a published one reused
SC="$H/staging/kube-webhook-certgen"
cgbuild() { # ARCH TAG -> build-certgen.sh's build.json of a throwaway certgen
  local d
  d="$(image "$SC" "$2-$1" "$1" "$COMMIT")"
  jq -n --arg a "$1" --arg t "$2" --arg c "$COMMIT" --arg r "$SC" --arg d "$d" '{kind: "certgen", commit: $c,
    version: "v1.6.9", tag: $t, arch: $a, certgen: {repository: $r, tag: ($t + "-" + $a), digest: $d},
    go_image: ("golang:1.26.11-alpine3.23@sha256:" + ("c" * 64)),
    base_image: ("gcr.io/distroless/static:nonroot@sha256:" + ("e" * 64)), sbom: {certgen: "sbom.cdx.json"}}' \
    > "cg-$1-$2.json"
}
cgbuild amd64 v1.6.9-p12345678; cgbuild arm64 v1.6.9-p12345678; cgbuild arm64 v1.6.9-p87654321
GI="$("$STAGE" index "$SC" v1.6.9-p12345678 "$(field .certgen.digest cg-amd64-v1.6.9-p12345678.json)" \
  "$(field .certgen.digest cg-arm64-v1.6.9-p12345678.json)" 2>>"$LOG")"
case_ "a certgen this release builds: its index, published by this release" expect-ok sh -c "
  '$STAGE' certgen '$GI' cg-amd64-v1.6.9-p12345678.json cg-arm64-v1.6.9-p12345678.json > cg.json &&
  jq -e --arg i '$GI' '.index == \$i and .tag == \"v1.6.9-p12345678\" and .published_by_this_release == true
    and (.platforms | keys) == [\"amd64\", \"arm64\"]' cg.json"
case_ "certgen builds of two tags are refused" expect-fail "$STAGE" certgen "$GI" cg-amd64-v1.6.9-p12345678.json cg-arm64-v1.6.9-p87654321.json
case_ "a published certgen to reuse: the tag's index and platforms, not published again" expect-ok sh -c "
  '$STAGE' certgen-reuse '$SC' v1.6.9-p12345678 > cg-reuse.json &&
  jq -e --slurpfile b cg.json '.index == \$b[0].index and .platforms == \$b[0].platforms
    and .published_by_this_release == false' cg-reuse.json"
case_ "a certgen tag that does not exist is not reused" expect-fail "$STAGE" certgen-reuse "$SC" v1.6.9-p00000000
case_ "certgen's provenance names the source, the Go image and the distroless base" expect-ok sh -c "
  '$PROV' certgen cg-arm64-v1.6.9-p12345678.json .github/workflows/release.yml |
  jq -e --arg c '$COMMIT' '[.buildDefinition.resolvedDependencies[].digest] ==
    [{gitCommit: \$c}, {sha256: (\"c\" * 64)}, {sha256: (\"e\" * 64)}]
    and (.buildDefinition.resolvedDependencies[2].uri | startswith(\"pkg:oci/static@sha256%3A\"))'"
case_ "a controller build record is no certgen record" expect-fail "$PROV" certgen build-amd64-473215ec.json .github/workflows/release.yml
jq --slurpfile c cg.json '.certgen = $c[0]' record.json > record-cg.json
case_ "the gate's copy of the record's certgen" expect-ok "$STAGE" pull record-cg.json certgen arm64 "$LOCAL:certgen-arm64"

# the release record (record.py) from the staged record with its certgen part and the gate
REC="$HERE/record.py"; REV="$HERE/revision.sh"
jq --slurpfile c cg.json '.certgen = $c[0]' record.json > staged-cg.json
"$GATE" predicate staged-cg.json build=success smoke=success suites=success > gate-cg.json 2>>"$LOG"
GA="sha256:$(printf 'f%.0s' {1..64})"
case_ "the release record of a gated build passes revision.sh check-record" expect-ok sh -c "
  '$REC' build staged-cg.json gate-cg.json '$GA' 0123456789abcdef > release-record.json &&
  '$REV' check-record release-record.json &&
  jq -e --arg ci '$CI' '.index_digest == \$ci and .certgen.published_by_this_release == true
    and .certgen.tag == \"v1.6.9-p12345678\" and .gate_attestation_digest == \"$GA\" and .kind == \"build\"' release-record.json"
case_ "a gate about another staged record makes no release record" expect-fail "$REC" build staged-cg.json gate.json "$GA" 0123456789abcdef
case_ "a staged record without certgen makes no release record" expect-fail "$REC" build record.json gate.json "$GA" 0123456789abcdef

echo "$pass of $((pass + fail)) cases pass (log: $LOG)"
[ "$fail" = 0 ]
exit
}
