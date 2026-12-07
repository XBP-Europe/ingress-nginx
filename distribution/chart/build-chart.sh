#!/usr/bin/env bash
# Build the Helm chart: charts/ingress-nginx of an exact commit of this repository + the overlay in
# distribution/chart/ (values.yaml deep-merged into the chart's, templates/ added), optionally with a
# controller image pinned as the default.
#
#   distribution/chart/build-chart.sh --out DIR [--commit REV] [--name ingress-nginx] [--version V]
#     [--tag v1.15.19-dev.g<sha8> --image-host HOST --image-path PATH --digest sha256:…]
#     [--certgen-tag v1.6.9-p<hash> --certgen-digest sha256:… [--certgen-path PATH]]
#
# --certgen-*: the admission webhook jobs' kube-webhook-certgen pinned too (a release pins every image it
# pulls, plan §6), on --image-host, path --certgen-path [the controller's path with kube-webhook-certgen].
#
# Writes DIR/<name>/ and prints CHART_DIR=…, CHART_VERSION=… and CHART_OVERLAY=… (last three lines).
# Version: --version, else for a dev image tag (--tag v…-dev.g<sha8>) <chart version>-dev.g<sha8>, else
# <chart version>-dev.c<overlay hash>. Release versions (numeric, from the release pipeline) are always
# given with --version. The overlay hash (first 8 hex of the sha256 over the overlay files) is the
# Chart.yaml annotation xbp-europe/overlay. DIR must be readable by Docker (yq runs in a container).
{  # parsed as a whole before it runs: bash reads a script while executing it, and editing a running
   # script made it execute shifted code
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(git -C "$HERE" rev-parse --show-toplevel)"
YQ="$(sed -n 's/^YQ=//p' "$HERE/../lint.sh")"   # digest-pinned mikefarah/yq, as in lint.sh
COMMIT_REV=HEAD; OUT=""; NAME=ingress-nginx; TAG=""; IMG_HOST=""; IMG_PATH=""; DIGEST=""; VERSION=""
CG_TAG=""; CG_DIGEST=""; CG_PATH=""
while [ $# -gt 0 ]; do
  case "$1" in
    --commit) COMMIT_REV="$2"; shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    --name) NAME="$2"; shift 2 ;;
    --tag) TAG="$2"; shift 2 ;;
    --image-host) IMG_HOST="$2"; shift 2 ;;
    --image-path) IMG_PATH="$2"; shift 2 ;;
    --digest) DIGEST="$2"; shift 2 ;;
    --certgen-tag) CG_TAG="$2"; shift 2 ;;
    --certgen-digest) CG_DIGEST="$2"; shift 2 ;;
    --certgen-path) CG_PATH="$2"; shift 2 ;;
    --version) VERSION="$2"; shift 2 ;;
    -h|--help) sed -n '2,/^{  # parsed/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option: $1 (see --help)" >&2; exit 2 ;;
  esac
done
die() { echo "ERROR: $*" >&2; exit 1; }
[ -n "$OUT" ] || die "--out is required"
[ -n "$YQ" ] || die "no YQ image pin in lint.sh"
COMMIT="$(git -C "$REPO" rev-parse -q --verify "$COMMIT_REV^{commit}")" || die "--commit $COMMIT_REV is no commit of $REPO"
if [ -n "$TAG" ]; then
  [ -n "$IMG_HOST" ] && [ -n "$IMG_PATH" ] && [[ "$DIGEST" =~ ^sha256:[0-9a-f]{64}$ ]] ||
    die "--tag needs --image-host, --image-path and --digest sha256:…"
fi
if [ -n "$CG_TAG$CG_DIGEST" ]; then
  [ -n "$TAG" ] && [ -n "$CG_TAG" ] && [[ "$CG_DIGEST" =~ ^sha256:[0-9a-f]{64}$ ]] ||
    die "--certgen-tag needs --certgen-digest sha256:… and the controller's --tag"
  CG_PATH="${CG_PATH:-${IMG_PATH%/*}/kube-webhook-certgen}"
fi

mkdir -p "$OUT"; OUT="$(cd "$OUT" && pwd)"
rm -rf "${OUT:?}/src" "${OUT:?}/$NAME"; mkdir -p "$OUT/src"
git -C "$REPO" archive "$COMMIT" charts/ingress-nginx | tar -x -C "$OUT/src"
mv "$OUT/src/charts/ingress-nginx" "$OUT/$NAME"; rm -rf "$OUT/src"
CD="$OUT/$NAME"

# overlay hash: file names + contents of values.yaml and templates/* of the same commit, in name order
OVERLAY_FILES="$(git -C "$REPO" ls-tree -r --name-only "$COMMIT" distribution/chart/values.yaml distribution/chart/templates | sort)"
[ -n "$OVERLAY_FILES" ] || die "no overlay in distribution/chart/ of ${COMMIT:0:8}"
HASH="$(for f in $OVERLAY_FILES; do printf '%s\n' "${f#distribution/chart/}"; git -C "$REPO" show "$COMMIT:$f"; done | sha256sum | cut -c1-8)"
UP_VERSION="$(sed -n 's/^version: //p' "$CD/Chart.yaml")"
if [ -z "$VERSION" ]; then
  case "$TAG" in
    "") VERSION="${UP_VERSION}-dev.c${HASH}" ;;
    v*-dev.g*) [[ "$TAG" =~ ^v[0-9.]+-dev\.g[0-9a-f]{8}$ ]] || die "--tag $TAG is not v<version>-dev.g<8 hex>"
               VERSION="${UP_VERSION}-${TAG#v*-}" ;;
    *) die "a release image tag ($TAG) needs the chart --version of that release" ;;
  esac
fi

python3 - "$CD" "$NAME" "$VERSION" "$TAG" "$IMG_HOST" "$IMG_PATH" "$DIGEST" "$COMMIT" "$HASH" \
  "$CG_TAG" "$CG_PATH" "$CG_DIGEST" <<'PY'
import re, sys
d, name, version, tag, host, image, digest, commit, overlay, cg_tag, cg_path, cg_digest = sys.argv[1:]
c = open(f"{d}/Chart.yaml").read()
c, n1 = re.subn(r"(?m)^name: .*$", f"name: {name}", c)
c, n2 = re.subn(r"(?m)^version: .*$", f"version: {version}", c)
c, n4 = re.subn(r"(?m)^annotations:\n", f"annotations:\n  xbp-europe/overlay: {overlay}\n", c)
assert n4 == 1, "Chart.yaml has no annotations block"
n3 = 1
if tag:
    c, n3 = re.subn(r"(?m)^appVersion: .*$", f"appVersion: {tag}", c)
assert n1 == n2 == n3 == 1, "Chart.yaml layout changed"
c += f"# Built by distribution/chart/build-chart.sh: charts/ingress-nginx of {commit} + overlay distribution/chart/\n"
open(f"{d}/Chart.yaml", "w").write(c)
if tag:
    v = open(f"{d}/values.yaml").read()
    start = v.index("controller:\n  name: controller\n")
    end = v.index("    pullPolicy:", start)
    block = v[start:end]
    new, n = re.subn(r"(?m)^    # registry: .*\n", f"    registry: {host}\n", block)
    new, m = re.subn(r"(?m)^    image: .*$", f"    image: {image}", new)
    new, t = re.subn(r'(?m)^    tag: .*$', f'    tag: "{tag}"', new)
    new, g = re.subn(r'(?m)^    digest: .*$', f'    digest: "{digest}"', new)
    assert n == m == t == g == 1, f"controller.image block layout changed ({n},{m},{t},{g})"
    v = v[:start] + new + v[end:]
    if cg_tag:
        start = v.index("    patch:\n      enabled: true\n      image:\n")
        end = v.index("        pullPolicy:", start)
        block = v[start:end]
        new, n = re.subn(r"(?m)^        # registry: .*\n", f"        registry: {host}\n", block)
        new, m = re.subn(r"(?m)^        image: .*$", f"        image: {cg_path}", new)
        new, t = re.subn(r'(?m)^        tag: .*$', f'        tag: "{cg_tag}"', new)
        new, g = re.subn(r'(?m)^        digest: .*$', f'        digest: "{cg_digest}"', new)
        assert n == m == t == g == 1, f"admissionWebhooks.patch.image block layout changed ({n},{m},{t},{g})"
        v = v[:start] + new + v[end:]
    open(f"{d}/values.yaml", "w").write(v)
PY

# deep merge (maps merge, lists and scalars replace) with the digest-pinned yq, in a directory Docker can
# read; the overlay of the same commit
git -C "$REPO" show "$COMMIT:distribution/chart/values.yaml" > "$CD/.overlay-values.yaml"
docker run --rm --user "$(id -u):$(id -g)" -v "$CD:/c" -w /c "$YQ" eval-all \
  '. as $item ireduce ({}; . * $item)' values.yaml .overlay-values.yaml > "$CD/values.merged.yaml" ||
  die "yq merge of the overlay failed"
mv "$CD/values.merged.yaml" "$CD/values.yaml"; rm -f "$CD/.overlay-values.yaml"
git -C "$REPO" archive "$COMMIT" distribution/chart/templates | tar -x -C "$CD/templates" --strip-components=3
echo "chart $NAME $VERSION: charts/ingress-nginx of ${COMMIT:0:8} ($UP_VERSION) + overlay c$HASH${TAG:+, image $IMG_HOST/$IMG_PATH:$TAG@$DIGEST}${CG_TAG:+, certgen $IMG_HOST/$CG_PATH:$CG_TAG@$CG_DIGEST}"
echo "CHART_DIR=$CD"
echo "CHART_VERSION=$VERSION"
echo "CHART_OVERLAY=$HASH"
exit
}
