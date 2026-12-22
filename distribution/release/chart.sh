#!/usr/bin/env bash
# The chart of a release (plan §6, §7 step 4). It contains N (version, appVersion, image tags), so it is built
# after the reservation, from xbp-rev/<N>'s record, then staged by digest and gated before it is published.
#
#   chart.sh input-hash COMMIT             the chart input hash of COMMIT (in the release record): the sha256
#                                          over the git trees of charts/ingress-nginx and distribution/chart
#                                          (templates, values, the overlay and its build), first 16 hex
#   chart.sh version COMMIT N              the release chart version <major>.<minor>.<patch x M + N> of the
#                                          chart in COMMIT (distribution/chart/chart-version.py version)
#   chart.sh build RECORD N PUBLIC OUT     the release chart of the record (revision.sh record) into OUT: that
#                                          version, appVersion v<version>-xbp.<N>, the controller and certgen
#                                          pinned by digest under PUBLIC (ghcr.io/xbp-europe/ingress-nginx);
#                                          prints the chart directory
#   chart.sh images CHART_DIR              every image the chart renders with its defaults, one per line
#   chart.sh check-images CHART_DIR REF... the chart renders exactly the images REF... and no other
#   chart.sh check-render DEV_DIR REL_DIR  the release chart renders as the dev chart of the same commit (the
#                                          one the image gate tested) but for version, appVersion and images
#   chart.sh check-order VERSION REPO      VERSION sorts above every version of its line in the chart
#                                          repository REPO (its tags; none yet: the first release). Not
#                                          versions: the tags sha256-<digest>[.<suffix>] that cosign and
#                                          oras create for signatures where a registry has no referrers API
#                                          (ghcr.io); every other tag must be a version
#   chart.sh push CHART_DIR OCI_PREFIX     helm package, then helm push to OCI_PREFIX (the chart lands at
#                                          OCI_PREFIX/<name>); prints the pushed chart's digest. A failed push
#                                          is tried again with the same package: PUSH_ATTEMPTS (4) attempts,
#                                          attempt x PUSH_RETRY_SECONDS (15) apart
#
# Needs helm (distribution/smoke/fetch-tools.sh), crane, git, jq, python3. REGISTRY_PLAIN_HTTP=1: a local
# test registry. Exit 0 ok, 1 failed, 2 usage.
{  # parsed as a whole before it runs: bash reads a script while executing it, and editing a running
   # script made it execute shifted code
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(git -C "$HERE" rev-parse --show-toplevel)"
die() { echo "ERROR: $*" >&2; exit 1; }
usage() { sed -n '2,/^{  # parsed/p' "$0" | sed '$d; s/^# \{0,1\}//' >&2; exit 2; }
HELM_NET=(); CRANE=()
if [ "${REGISTRY_PLAIN_HTTP:-0}" = 1 ]; then HELM_NET=(--plain-http); CRANE=(--insecure); fi
is_digest() { [[ "$1" =~ ^sha256:[0-9a-f]{64}$ ]]; }
commit() { git -C "$REPO" rev-parse -q --verify "$1^{commit}" || die "no commit $1"; }

input_hash() { # COMMIT
  local c; c="$(commit "$1")"
  printf '%s\n%s\n' "$(git -C "$REPO" rev-parse "$c:charts/ingress-nginx")" "$(git -C "$REPO" rev-parse "$c:distribution/chart")" |
    sha256sum | cut -c1-16
}

version() { # COMMIT N
  local c up; c="$(commit "$1")"
  up="$(git -C "$REPO" show "$c:charts/ingress-nginx/Chart.yaml" | sed -n 's/^version: //p')"
  python3 -I "$REPO/distribution/chart/chart-version.py" --table <(git -C "$REPO" show "$c:distribution/chart-multiplier") \
    version "$up" "$2"
}

render() { # CHART_DIR -> the manifests with the chart's defaults
  helm template xbp "$1" --namespace ingress-nginx
}

images() { # CHART_DIR
  render "$1" | sed -n 's/^[[:space:]]*image:[[:space:]]*//p' | tr -d '"'"'" | sort -u
}

build() { # RECORD N PUBLIC OUT
  local rec="$1" n="$2" pub="$3" out="$4" c v ver cg_tag cg_idx idx
  [[ "$n" =~ ^[0-9]+$ ]] || usage
  c="$(jq -r .source_commit "$rec")"; v="$(jq -r .controller_version "$rec")"
  idx="$(jq -r .index_digest "$rec")"; cg_tag="$(jq -r .certgen.tag "$rec")"; cg_idx="$(jq -r .certgen.index_digest "$rec")"
  if ! is_digest "$idx" || ! is_digest "$cg_idx"; then die "$rec has no controller or certgen digest"; fi
  ver="$(version "$c" "$n")"
  "$REPO/distribution/chart/build-chart.sh" --out "$out" --commit "$c" --version "$ver" --tag "$v-xbp.$n" \
    --image-host "${pub%%/*}" --image-path "${pub#*/}/controller" --digest "$idx" \
    --certgen-tag "$cg_tag" --certgen-digest "$cg_idx" >&2
  echo "$out/ingress-nginx"
}

check_images() { # CHART_DIR REF...
  local d="$1" got want; shift
  got="$(images "$d")"; want="$(printf '%s\n' "$@" | sort -u)"
  [ "$got" = "$want" ] || die "the chart renders"$'\n'"$got"$'\n'"instead of"$'\n'"$want"
  echo "the chart renders exactly: $(echo "$got" | tr '\n' ' ')"
}

check_render() { # DEV_DIR REL_DIR
  local d f
  for d in "$1" "$2"; do
    render "$d" > "$d.rendered" || die "cannot render $d"
    # the chart's own version and appVersion, and every image reference, become placeholders
    python3 -I - "$d/Chart.yaml" "$d.rendered" > "$d.normalized" <<'NORMALIZE'
import re, sys
chart = open(sys.argv[1]).read()
version = re.search(r"(?m)^version: (.+)$", chart).group(1).strip()
app = re.search(r"(?m)^appVersion: (.+)$", chart).group(1).strip().strip('"')
out = open(sys.argv[2]).read()
out = re.sub(r"(?m)^(\s*image:\s*).*$", r"\1<IMAGE>", out)
out = out.replace(version, "<VERSION>").replace(app, "<APPVERSION>")
print(out)
NORMALIZE
  done
  if ! f="$(diff -u "$1.normalized" "$2.normalized")"; then
    echo "$f" | head -40 >&2
    die "the release chart renders differently from the dev chart (beyond version, appVersion and images)"
  fi
  rm -f "$1.normalized" "$2.normalized" "$1.rendered" "$2.rendered"
  echo "the release chart renders as the dev chart, but for version, appVersion and images"
}

check_order() { # VERSION REPO
  local out tags
  if out="$(crane "${CRANE[@]}" ls "$2" 2>&1)"; then
    tags="$out"
  elif grep -qE 'NAME_UNKNOWN|NOT_FOUND|404' <<<"$out"; then
    tags=""; echo "no published chart in $2 yet"
  else
    die "cannot list the published versions of $2: $out"
  fi
  tags="$(grep -vE '^sha256-[0-9a-f]{64}(\.[a-z]+)?$' <<<"$tags" || true)"
  # shellcheck disable=SC2086  # one argument per published version
  python3 -I "$REPO/distribution/chart/chart-version.py" check-order "$1" $tags
}

push() { # CHART_DIR OCI_PREFIX
  local tmp out d i n="${PUSH_ATTEMPTS:-4}"
  tmp="$(mktemp -d)"
  helm package "$1" -d "$tmp" >/dev/null || die "helm package $1 failed"
  # ghcr.io can fail a push once (release 24's first run: 'failed to perform "Tag" on destination: <digest>:
  # not found' right after the upload); pushing the same package again is harmless
  for i in $(seq 1 "$n"); do
    out="$(helm push "$tmp"/*.tgz "oci://$2" "${HELM_NET[@]}" 2>&1)" && break
    echo "$out" >&2
    [ "$i" = "$n" ] && { rm -rf "$tmp"; die "helm push failed ($n attempts)"; }
    echo "helm push to oci://$2: attempt $i failed, again in $((i * ${PUSH_RETRY_SECONDS:-15}))s" >&2
    sleep "$((i * ${PUSH_RETRY_SECONDS:-15}))"
  done
  rm -rf "$tmp"
  d="$(sed -n 's/^Digest: //p' <<<"$out")"
  is_digest "$d" || { echo "$out" >&2; die "helm push printed no digest"; }
  echo "$d"
}

[ $# -ge 1 ] || usage
cmd="$1"; shift
case "$cmd" in
  input-hash) [ $# = 1 ] || usage; input_hash "$1" ;;
  version) [ $# = 2 ] || usage; version "$@" ;;
  build) [ $# = 4 ] || usage; build "$@" ;;
  images) [ $# = 1 ] || usage; images "$1" ;;
  check-images) [ $# -ge 2 ] || usage; check_images "$@" ;;
  check-render) [ $# = 2 ] || usage; check_render "$@" ;;
  check-order) [ $# = 2 ] || usage; check_order "$@" ;;
  push) [ $# = 2 ] || usage; push "$@" ;;
  *) usage ;;
esac
exit
}
