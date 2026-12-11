#!/usr/bin/env bash
# The Trivy image's signature, checked before a scan uses it: Aqua signs its release images keylessly from
# .github/workflows/reusable-release.yaml at the release's tag. In March 2026 Trivy's tags were force-pushed and
# malicious v0.69.4–6 published; the digest pin keeps us on our image, this keeps a pin from being moved to an
# image Aqua's release workflow did not sign (0.69.4 does not verify). Aqua publishes the same image (same
# digest) to ghcr.io and Docker Hub and signs both; we use ghcr.io's, which needs no Docker Hub token
# (ci/docker-hub-mirror.sh: Google's Docker Hub mirror has the image but not its signature).
#
#   distribution/registry/verify-trivy.sh IMAGE     IMAGE: ghcr.io/aquasecurity/trivy:<version>@sha256:<digest>
#                                                   (or Docker Hub's aquasec/trivy:<version>@sha256:<digest>)
#
# Needs cosign (PATH, else distribution/registry/fetch-tools.sh fetches the pinned one into
# distribution/registry/work/bin). Exit 0 when the signature verifies, 1 when not.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
die() { echo "ERROR: $*" >&2; exit 1; }
[ $# = 1 ] || die "usage: verify-trivy.sh ghcr.io/aquasecurity/trivy:<version>@sha256:<digest>"
img="$1"
[[ "$img" =~ ^(ghcr\.io/aquasecurity/trivy|(docker\.io/)?aquasec/trivy):([0-9]+\.[0-9]+\.[0-9]+)@sha256:[0-9a-f]{64}$ ]] ||
  die "$img is not ghcr.io/aquasecurity/trivy:<version>@sha256:<digest> (or aquasec/trivy)"
version="${BASH_REMATCH[3]}"
case "$img" in ghcr.io/*|docker.io/*) ref="$img" ;; *) ref="docker.io/$img" ;; esac
command -v cosign >/dev/null || { "$HERE/fetch-tools.sh" "$HERE/work/bin" >/dev/null; export PATH="$HERE/work/bin:$PATH"; }
identity="https://github.com/aquasecurity/trivy/.github/workflows/reusable-release.yaml@refs/tags/v$version"
if cosign verify "$ref" --certificate-identity "$identity" \
    --certificate-oidc-issuer https://token.actions.githubusercontent.com >/dev/null 2>"${TMPDIR:-/tmp}/verify-trivy.$$"; then
  rm -f "${TMPDIR:-/tmp}/verify-trivy.$$"
  echo "Trivy image verified: ${img%@*} signed by aquasecurity/trivy's reusable-release.yaml at v$version"
else
  tail -3 "${TMPDIR:-/tmp}/verify-trivy.$$" >&2; rm -f "${TMPDIR:-/tmp}/verify-trivy.$$"
  die "the Trivy image $img is not signed by $identity"
fi
