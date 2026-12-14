#!/usr/bin/env bash
# Download kind, kubectl and helm at pinned versions for this machine (linux, amd64 or arm64), verified by
# sha256, into DIR — for CI runners that have none of them. Existing verified binaries are reused.
#
#   smoke/fetch-tools.sh DIR        then: export PATH="DIR:$PATH"
#   smoke/fetch-tools.sh smoke/bin  kind-smoke.sh finds kind there without PATH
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
# Versions: Renovate's (.github/renovate.json); a bump needs the sha256 below from the project's own checksum
# file in the same change, or the download is refused.
# renovate: datasource=github-releases depName=kubernetes-sigs/kind
KIND_VERSION=v0.33.0
# renovate: datasource=github-releases depName=kubernetes/kubernetes
KUBECTL_VERSION=v1.35.12
# renovate: datasource=github-releases depName=helm/helm
HELM_VERSION=v3.22.2
# the projects' own checksum files (kind's also GitHub's asset digests), per architecture
case "$(uname -m)" in
  x86_64)
    A=amd64
    KIND_SHA=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d
    KUBECTL_SHA=8f92535a14b567adbda5b48f8192105ad42f53027d9b5f9edb869451809917e6
    HELM_SHA=ceb5ab7ba9f8e973a79c23fe68b5932dbf4f943cb2de0679aaf54e68794a9ffd ;;
  aarch64 | arm64)
    A=arm64
    KIND_SHA=20022bee6cfcd5086cb7234d218e3454e6090022f2a8f55d1fa7fcf42c3867a2
    KUBECTL_SHA=5b00a68918f73c03b370264504ba5d378b39493d3267130b69f29cab0e019569
    HELM_SHA=1206981b10ab2ec836a94c9b9041712baf465d58bf89841d57366d4e04c80e7d ;;
  *) echo "no pinned tools for $(uname -m)" >&2; exit 1 ;;
esac
fetch kind    "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_VERSION/kind-linux-$A" "$KIND_SHA"
fetch kubectl "https://dl.k8s.io/release/$KUBECTL_VERSION/bin/linux/$A/kubectl" "$KUBECTL_SHA"
fetch helm    "https://get.helm.sh/helm-$HELM_VERSION-linux-$A.tar.gz" "$HELM_SHA" "linux-$A/helm"
exit
}
