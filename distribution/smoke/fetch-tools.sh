#!/usr/bin/env bash
# Download kind, kubectl and helm at pinned versions (linux/amd64), verified by sha256, into DIR — for CI
# runners that have none of them. Existing verified binaries are reused.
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
fetch kind    https://github.com/kubernetes-sigs/kind/releases/download/v0.33.0/kind-linux-amd64 \
  aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d
fetch kubectl https://dl.k8s.io/release/v1.35.9/bin/linux/amd64/kubectl \
  3cfeaf80be482b435b0aa214aff6e0b2c312ee23c0ff20810c75517b6004c6eb
fetch helm    https://get.helm.sh/helm-v3.22.1-linux-amd64.tar.gz \
  896cf63684a42a723d61c980369d6e588330927deb13676ca0d85006dd6da0ea linux-amd64/helm
exit
}
