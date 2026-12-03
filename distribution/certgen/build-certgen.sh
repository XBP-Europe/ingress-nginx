#!/usr/bin/env bash
# Build kube-webhook-certgen (the admission webhook's certificate job image, run by the Helm hooks on every
# install/upgrade) from images/kube-webhook-certgen/rootfs of an exact commit of this repository.
#
#   distribution/certgen/build-certgen.sh [--commit REV] [--registry REG] [--push]
#
# Builds with the Go of GOLANG_VERSION in the golang image pinned by distribution/go-image (the same as the
# controller) on the distroless base the Dockerfile pins by digest, checks the Go version in the binary,
# gates on Trivy (fixable HIGH/CRITICAL) and govulncheck (reachable), and tags
# <registry>/kube-webhook-certgen:<images/kube-webhook-certgen/TAG>-p<hash of the inputs>. The inputs are
# the certgen source tree (its git tree hash: code, go.mod, Dockerfile), the Go image and this script, so
# a commit that changes none of them gives the same tag and the published image is reused.
#
# Options: --commit REV [HEAD]; --registry REG [localhost/ingress-nginx], required with --push; --push.
{  # parsed as a whole before it runs: bash reads a script while executing it, and editing a running
   # script made it execute shifted code
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(git -C "$HERE" rev-parse --show-toplevel)"
REPO_URL=https://github.com/XBP-Europe/ingress-nginx
COMMIT_REV=HEAD
REGISTRY=localhost/ingress-nginx
REGISTRY_GIVEN=0
PUSH=0
TRIVY_IMAGE="$(sed -n 's/^TRIVY_IMAGE=//p' "$HERE/../build-ingress-nginx.sh")"
GOVULNCHECK_VERSION="$(sed -n 's/^GOVULNCHECK_VERSION=//p' "$HERE/../build-ingress-nginx.sh")"
CLEAN_IMAGE="$(sed -n 's/^PLATFORM_PROBE_IMAGE=//p' "$HERE/../build-ingress-nginx.sh")"
while [ $# -gt 0 ]; do
  case "$1" in
    --commit) COMMIT_REV="$2"; shift 2 ;;
    --registry) REGISTRY="$2"; REGISTRY_GIVEN=1; shift 2 ;;
    --push) PUSH=1; shift ;;
    -h|--help) sed -n '2,/^{  # parsed/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option: $1 (see --help)" >&2; exit 2 ;;
  esac
done
die() { echo "ERROR: $*" >&2; exit 1; }
step() { printf '\n==> %s\n' "$*"; }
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
REF="$REGISTRY/kube-webhook-certgen:${CG_VERSION}-${HASH}"
echo "certgen $CG_VERSION from ${COMMIT:0:8} (tree ${CG_TREE:0:12}), $GO_PIN, base $DISTROLESS -> $REF"

step "stage source"
W="$(mktemp -d)"
trap 'docker run --rm -v "$W:/w" "$CLEAN_IMAGE" sh -c "rm -rf /w/*" >/dev/null 2>&1; rm -rf "$W" 2>/dev/null' EXIT
git -C "$REPO" archive "$COMMIT" "$CG_PATH" | tar -x -C "$W"
R="$W/$CG_PATH"

step "build"
docker buildx build --quiet --load --platform linux/amd64 --build-arg "GOLANG_VERSION=$GO_IMAGE_ARG" \
  --label "org.opencontainers.image.source=$REPO_URL" \
  --label "org.opencontainers.image.revision=$COMMIT" --label "org.opencontainers.image.version=$CG_VERSION" \
  -t "$REF" "$R" >/dev/null || die "docker build failed"

step "verify"
docker create --name "cg-$$" "$REF" >/dev/null && docker cp "cg-$$:/kube-webhook-certgen" "$W/bin" >/dev/null && docker rm "cg-$$" >/dev/null
have_go="$(grep -aoE 'go1\.[0-9]+\.[0-9]+' "$W/bin" | sort -u | tr '\n' ' ')"
[ "$have_go" = "go$GO_VER " ] || die "binary compiled with '${have_go% }', expected go$GO_VER"
echo "binary compiled with go$GO_VER"
trivy_out="$(docker run --rm -v /var/run/docker.sock:/var/run/docker.sock "$TRIVY_IMAGE" image --quiet --scanners vuln --format json "$REF")"
fixable="$(echo "$trivy_out" | python3 -c '
import json, sys
d = json.load(sys.stdin); n = 0
for r in d.get("Results", []):
    for v in r.get("Vulnerabilities") or []:
        n += 1
        if v["Severity"] in ("HIGH", "CRITICAL") and v.get("FixedVersion"): print(v["VulnerabilityID"], v["PkgName"], v["InstalledVersion"], "->", v["FixedVersion"])
print(f"Trivy: {n} findings", file=sys.stderr)')"
[ -z "$fixable" ] || { echo "$fixable" | sed 's/^/  /'; die "fixable HIGH/CRITICAL findings"; }
echo "no fixable HIGH/CRITICAL findings"
reach="$(docker run --rm -v "$R:/src" -w /src -e GOTOOLCHAIN=local "golang:$GO_IMAGE_ARG" sh -c \
  "GOBIN=/tmp/b go install golang.org/x/vuln/cmd/govulncheck@$GOVULNCHECK_VERSION >/dev/null 2>&1 && /tmp/b/govulncheck ." 2>&1 || true)"
echo "$reach" | grep -q 'No vulnerabilities found' && echo "govulncheck: no reachable vulnerabilities" ||
  { echo "$reach" | tail -15; die "govulncheck reports reachable vulnerabilities"; }

if [ "$PUSH" = 1 ]; then
  step "push"
  docker push -q "$REF" >/dev/null
  echo "pushed $REF@$(docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$REF" | grep -m1 "^${REF%:*}@" | cut -d@ -f2)"
else
  step "push skipped (--push)"; echo "local image $REF"
fi
exit
}
