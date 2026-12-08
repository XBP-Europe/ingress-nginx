#!/usr/bin/env bash
# Download the registry tools at pinned versions for this machine (linux, amd64 or arm64), verified by
# sha256, into DIR: crane (go-containerregistry: copies by digest, tags), oras (OCI referrers: copies an
# artifact with its signatures and attestations) and cosign (signs and attests, verifies). Existing verified
# binaries are reused.
#
#   distribution/registry/fetch-tools.sh DIR        then: export PATH="DIR:$PATH"
#
# The checksums are the projects' own release checksum files, which match GitHub's asset digests.
{  # parsed as a whole before it runs: bash reads a script while executing it, and editing a running
   # script made it execute shifted code
set -euo pipefail
DIR="${1:?usage: fetch-tools.sh DIR}"; mkdir -p "$DIR"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
fetch() { # name url sha256 [tar member]
  if [ -x "$DIR/$1" ] && [ "$(cat "$DIR/.$1.sha256" 2>/dev/null)" = "$3" ]; then echo "$1 ok (cached)"; return; fi
  curl -fsSL "$2" -o "$T/dl" || { echo "cannot download $2" >&2; exit 1; }
  echo "$3  $T/dl" | sha256sum -c --quiet - || { echo "sha256 mismatch for $2" >&2; exit 1; }
  if [ -n "${4:-}" ]; then tar -xzf "$T/dl" -C "$T" "$4" && mv "$T/$4" "$DIR/$1"; else mv "$T/dl" "$DIR/$1"; fi
  chmod +x "$DIR/$1"; echo "$3" > "$DIR/.$1.sha256"; echo "$1 ok"
}
# Versions: Renovate's (.github/renovate.json); a bump needs the six sha256 below from the projects' own
# checksum files in the same change, or the download is refused.
# renovate: datasource=github-releases depName=google/go-containerregistry
CRANE_VERSION=v0.22.1
# renovate: datasource=github-releases depName=oras-project/oras
ORAS_VERSION=v1.4.0
# renovate: datasource=github-releases depName=sigstore/cosign
COSIGN_VERSION=v3.1.6
case "$(uname -m)" in
  x86_64)
    A=amd64; CRANE_A=x86_64
    CRANE_SHA=0ab7a1d6932a213aed964ce97666c3077fe691c8606413674a8b3e0b9ec4cda0
    ORAS_SHA=d8e1dce2fd8ce996f1d901845b688eb0cf505a6082897606f053825bb47935d1
    COSIGN_SHA=318a99ade4156a0c4113aa983b46c0a0830fa7896a096c63121ee47b610a94c6 ;;
  aarch64 | arm64)
    A=arm64; CRANE_A=arm64
    CRANE_SHA=898c0cff975f898a33e8c4580bdafb0e7c02c7faa33374e946762f97c4ab7110
    ORAS_SHA=0791fc200831563e498638d30e8ee8aac20ad1da2610760120fe3f770e12a8a4
    COSIGN_SHA=bbb2ebc765f483cf9fac42da8763dddc2b55b350ee12ea0c44a520a6d6d52334 ;;
  *) echo "no pinned tools for $(uname -m)" >&2; exit 1 ;;
esac
fetch crane  "https://github.com/google/go-containerregistry/releases/download/$CRANE_VERSION/go-containerregistry_Linux_$CRANE_A.tar.gz" \
  "$CRANE_SHA" crane
fetch oras   "https://github.com/oras-project/oras/releases/download/$ORAS_VERSION/oras_${ORAS_VERSION#v}_linux_$A.tar.gz" \
  "$ORAS_SHA" oras
fetch cosign "https://github.com/sigstore/cosign/releases/download/$COSIGN_VERSION/cosign-linux-$A" "$COSIGN_SHA"
exit
}
