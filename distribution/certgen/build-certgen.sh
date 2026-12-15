#!/usr/bin/env bash
# Build kube-webhook-certgen (the admission webhook's certificate job image, run by the Helm hooks on every
# install/upgrade) from images/kube-webhook-certgen/rootfs of an exact commit of this repository.
#
#   distribution/certgen/build-certgen.sh [options]
#
# Builds with the Go of GOLANG_VERSION in the golang image pinned by distribution/go-image (the same as the
# controller) on the distroless base the Dockerfile pins by digest, checks the binary's Go version and
# architecture, gates on Trivy (fixable HIGH/CRITICAL) and govulncheck (reachable), and tags
# <registry>/kube-webhook-certgen:<images/kube-webhook-certgen/TAG>-p<hash of the inputs>. The inputs are
# the certgen source tree (its git tree hash: code, go.mod, Dockerfile), the Go image and this script, so
# a commit that changes none of them gives the same tag and the published image is reused (plan §6, §7).
#
# Options (defaults in brackets):
#   --commit REV        the commit to build                                                        [HEAD]
#   --registry REG      image repository prefix; required with --push               [localhost/ingress-nginx]
#   --arch amd64|arm64  target architecture, built natively only: the Dockerfile takes its final base for the
#                       build platform ($BUILDPLATFORM), so a cross build would put the binary on the wrong
#                       base                                                          [this machine's]
#   --arch-suffix       tag <tag>-<arch>: the per-architecture images of a multi-arch release, which the
#                       release combines into the index <tag>
#   --push              push to --registry; with --report-dir also write build.json (commit, tag, the pushed
#                       digest, Go image, base) and a CycloneDX SBOM there, for the release's attestations
#   --report-dir DIR    Trivy report and SBOM                                         [none: not kept]
#   --print-ref         print <registry>/kube-webhook-certgen:<tag> of the commit and stop (no build): the
#                       release looks it up to reuse a published certgen
{  # parsed as a whole before it runs: bash reads a script while executing it, and editing a running
   # script made it execute shifted code
set -euo pipefail
# No default build attestations: with Docker's containerd image store (Docker 29, the ubuntu-26.04 runners) a build
# otherwise stores an index of the image and a provenance attestation, which docker save and docker push carry
# along; with the classic store (Docker 28) builds have none. Our provenance comes from the release workflow.
export BUILDX_NO_DEFAULT_ATTESTATIONS=1
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(git -C "$HERE" rev-parse --show-toplevel)"
REPO_URL=https://github.com/XBP-Europe/ingress-nginx
COMMIT_REV=HEAD
REGISTRY=localhost/ingress-nginx
REGISTRY_GIVEN=0
PUSH=0
ARCH=""
ARCH_SUFFIX=0
REPORT_DIR=""
PRINT_REF=0
TRIVY_IMAGE="$(sed -n 's/^TRIVY_IMAGE=//p' "$HERE/../build-ingress-nginx.sh")"
GOVULNCHECK_VERSION="$(sed -n 's/^GOVULNCHECK_VERSION=//p' "$HERE/../build-ingress-nginx.sh")"
CLEAN_IMAGE="$(sed -n 's/^PLATFORM_PROBE_IMAGE=//p' "$HERE/../build-ingress-nginx.sh")"
while [ $# -gt 0 ]; do
  case "$1" in
    --commit) COMMIT_REV="$2"; shift 2 ;;
    --registry) REGISTRY="$2"; REGISTRY_GIVEN=1; shift 2 ;;
    --arch) ARCH="$2"; shift 2 ;;
    --arch-suffix) ARCH_SUFFIX=1; shift ;;
    --push) PUSH=1; shift ;;
    --report-dir) REPORT_DIR="$2"; shift 2 ;;
    --print-ref) PRINT_REF=1; shift ;;
    -h|--help) sed -n '2,/^{  # parsed/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option: $1 (see --help)" >&2; exit 2 ;;
  esac
done
die() { echo "ERROR: $*" >&2; exit 1; }
step() { [ "$PRINT_REF" = 1 ] || printf '\n==> %s\n' "$*"; }
[ "$PUSH" = 0 ] || [ "$REGISTRY_GIVEN" = 1 ] || die "--push needs --registry"

step "inputs"
COMMIT="$(git -C "$REPO" rev-parse -q --verify "$COMMIT_REV^{commit}")" || die "--commit $COMMIT_REV is no commit of $REPO"
CG_PATH=images/kube-webhook-certgen/rootfs
CG_TREE="$(git -C "$REPO" rev-parse "$COMMIT:$CG_PATH")"
CG_VERSION="$(git -C "$REPO" show "$COMMIT:images/kube-webhook-certgen/TAG" | tr -d '[:space:]')"
GO_VER="$(git -C "$REPO" show "$COMMIT:GOLANG_VERSION" | tr -d '[:space:]')"
GO_PIN="$(git -C "$REPO" show "$COMMIT:distribution/go-image" | tr -d '[:space:]')"
[[ "$GO_PIN" =~ ^golang:${GO_VER//./\\.}-[^@]+@sha256:[0-9a-f]{64}$ ]] ||
  die "distribution/go-image ($GO_PIN) is not golang:$GO_VER-<suffix>@sha256:<64 hex>"
GO_IMAGE_ARG="${GO_PIN#golang:}"   # the Dockerfile's FROM golang:${GOLANG_VERSION}
DISTROLESS="$(git -C "$REPO" show "$COMMIT:$CG_PATH/Dockerfile" | sed -n 's#^FROM --platform=\$BUILDPLATFORM \(gcr.io/distroless/[^ ]*\)$#\1#p')"
[[ "$DISTROLESS" =~ @sha256:[0-9a-f]{64}$ ]] || die "the certgen Dockerfile's distroless base is not pinned by digest: '${DISTROLESS:-none}'"
HASH="p$(printf '%s\n' "$CG_TREE" "$GO_PIN" | cat - "$0" | sha256sum | cut -c1-8)"
TAG="${CG_VERSION}-${HASH}"
INDEX_REF="$REGISTRY/kube-webhook-certgen:$TAG"
if [ "$PRINT_REF" = 1 ]; then echo "$INDEX_REF"; exit 0; fi

case "$(uname -m)" in x86_64) HOST_ARCH=amd64 ;; aarch64|arm64) HOST_ARCH=arm64 ;; *) HOST_ARCH="$(uname -m)" ;; esac
ARCH="${ARCH:-$HOST_ARCH}"
case "$ARCH" in amd64|arm64) ;; *) die "--arch must be amd64 or arm64, not '$ARCH'" ;; esac
[ "$ARCH" = "$HOST_ARCH" ] || die "certgen builds natively only (--arch $ARCH on a $HOST_ARCH machine): see --arch"
REF="$INDEX_REF"; [ "$ARCH_SUFFIX" = 0 ] || REF="$INDEX_REF-$ARCH"
echo "certgen $CG_VERSION from ${COMMIT:0:8} (tree ${CG_TREE:0:12}), $GO_PIN, base $DISTROLESS -> $REF ($ARCH)"

step "stage source"
W="$(mktemp -d)"
trap 'docker run --rm -v "$W:/w" "$CLEAN_IMAGE" sh -c "rm -rf /w/*" >/dev/null 2>&1; rm -rf "$W" 2>/dev/null' EXIT
git -C "$REPO" archive "$COMMIT" "$CG_PATH" | tar -x -C "$W"
R="$W/$CG_PATH"

step "build"
docker buildx build --quiet --load --platform "linux/$ARCH" --build-arg "GOLANG_VERSION=$GO_IMAGE_ARG" \
  --label "org.opencontainers.image.source=$REPO_URL" \
  --label "org.opencontainers.image.revision=$COMMIT" --label "org.opencontainers.image.version=$CG_VERSION" \
  -t "$REF" "$R" >/dev/null || die "docker build failed"

step "verify"
docker create --name "cg-$$" "$REF" >/dev/null && docker cp "cg-$$:/kube-webhook-certgen" "$W/bin" >/dev/null && docker rm "cg-$$" >/dev/null
have_go="$(grep -aoE 'go1\.[0-9]+\.[0-9]+' "$W/bin" | sort -u | tr '\n' ' ')"
[ "$have_go" = "go$GO_VER " ] || die "binary compiled with '${have_go% }', expected go$GO_VER"
elf="$(od -An -tx1 -j18 -N2 "$W/bin" | tr -d ' \n')"
case "$ARCH:$elf" in amd64:3e00|arm64:b700) ;; *) die "the binary is not an $ARCH binary (ELF e_machine $elf)" ;; esac
[ "$(docker image inspect -f '{{.Os}}/{{.Architecture}}' "$REF")" = "linux/$ARCH" ] || die "$REF is not a linux/$ARCH image"
echo "linux/$ARCH binary compiled with go$GO_VER"
RD="${REPORT_DIR:-$W/reports}"; mkdir -p "$RD"; RD="$(cd "$RD" && pwd)"
"$HERE/../registry/verify-trivy.sh" "$TRIVY_IMAGE" || die "the Trivy image does not verify"   # signed by Aqua's release workflow
trivy() {  # as the calling user, so the report stays deletable; docker group for the socket
  docker run --rm --user "$(id -u):$(id -g)" --group-add "$(stat -c %g /var/run/docker.sock)" -e HOME=/tmp \
    -v /var/run/docker.sock:/var/run/docker.sock -v "$RD:/out" "$TRIVY_IMAGE" "$@"
}
trivy image --quiet --scanners vuln --list-all-pkgs --format json --output /out/trivy-report.json "$REF" ||
  die "Trivy scan of $REF failed"
fixable="$(python3 -I -c '
import json, sys
d = json.load(open(sys.argv[1])); n = 0
for r in d.get("Results", []):
    for v in r.get("Vulnerabilities") or []:
        n += 1
        if v["Severity"] in ("HIGH", "CRITICAL") and v.get("FixedVersion"): print(v["VulnerabilityID"], v["PkgName"], v["InstalledVersion"], "->", v["FixedVersion"])
print(f"Trivy: {n} findings", file=sys.stderr)' "$RD/trivy-report.json")"
[ -z "$fixable" ] || { echo "$fixable" | sed 's/^/  /'; die "fixable HIGH/CRITICAL findings"; }
echo "no fixable HIGH/CRITICAL findings"
reach="$(docker run --rm -v "$R:/src" -w /src -e GOTOOLCHAIN=local "golang:$GO_IMAGE_ARG" sh -c \
  "GOBIN=/tmp/b go install golang.org/x/vuln/cmd/govulncheck@$GOVULNCHECK_VERSION >/dev/null 2>&1 && /tmp/b/govulncheck ." 2>&1 || true)"
if grep -q 'No vulnerabilities found' <<<"$reach"; then
  echo "govulncheck: no reachable vulnerabilities"
else
  echo "$reach" | tail -15; die "govulncheck reports reachable vulnerabilities"
fi

if [ "$PUSH" = 1 ]; then
  step "push"
  # crane uploads every layer itself (build-ingress-nginx.sh push_image: docker push would mount layers from
  # other repositories of the registry, which ghcr.io refuses into a package that does not exist yet)
  command -v crane >/dev/null || die "--push needs crane (distribution/registry/fetch-tools.sh)"
  docker save "$REF" -o "$W/push.tar" || die "cannot save $REF"
  pushed="$(crane push "$W/push.tar" "$REF")" || die "cannot push $REF"
  rm -f "$W/push.tar"; DIGEST="${pushed#*@}"
  [[ "$pushed" == "${REF%:*}@sha256:"* ]] && [[ "$DIGEST" =~ ^sha256:[0-9a-f]{64}$ ]] || die "pushed $REF but crane printed '$pushed'"
  echo "pushed $REF@$DIGEST"
  if [ -n "$REPORT_DIR" ]; then
    trivy convert --quiet --format cyclonedx --output /out/sbom.cdx.json /out/trivy-report.json ||
      die "Trivy could not convert the report into a CycloneDX SBOM"
    jq -n --arg commit "$COMMIT" --arg version "$CG_VERSION" --arg tag "$TAG" --arg arch "$ARCH" \
      --arg repo "${REF%:*}" --arg ptag "${REF##*:}" --arg digest "$DIGEST" --arg go "$GO_PIN" \
      --arg base "$DISTROLESS" '{kind: "certgen", commit: $commit, version: $version, tag: $tag, arch: $arch,
        certgen: {repository: $repo, tag: $ptag, digest: $digest}, go_image: $go, base_image: $base,
        sbom: {certgen: "sbom.cdx.json"}}' > "$RD/build.json"
    echo "build record: $RD/build.json"
  fi
else
  step "push skipped (--push)"; echo "local image $REF"
fi
exit
}
