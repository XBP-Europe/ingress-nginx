#!/usr/bin/env bash
# The mirror of the public releases into a private registry (plan §9.1): the private ghcr.io pipeline runs it
# hourly, from a pinned commit of this repository, with Artifact Registry as DEST. For every published, not
# withdrawn release N without a mirror record in DEST yet:
#   1. at the source: the release record (xbp-rev/<N>), the controller's signature, SBOM and provenance, its
#      gate attestation, and the chart attestation of N, which names the chart by digest;
#   2. copied by digest, with every referrer (signatures, SBOMs, provenance, the gate and chart attestations,
#      a refresh's .apk sets): the controller, its certgen when DEST does not have it yet, the chart;
#   3. tagged, never moving a tag: controller v<version>-xbp.<N>, certgen's tag, the chart's version;
#   4. verified in DEST: signatures, SBOM and provenance per platform (controller and certgen), the gate and
#      chart attestations, the chart's signature, every digest the record's; for a refresh, each platform's
#      .apk set at the digest its provenance binds;
#   5. the mirror record (N, the digests, what was verified, when) as DEST/mirror-record:xbp.<N>, last: a
#      release without one is mirrored again on the next run.
# The nginx base image is not mirrored (plan §9.1).
#
#   distribution/mirror/mirror.sh REMOTE PUBLIC CHARTS DEST DEST_CHARTS
#     REMOTE       the public repository (release tags and records)
#     PUBLIC       the image packages (ghcr.io/xbp-europe/ingress-nginx)
#     CHARTS       the chart repository (ghcr.io/xbp-europe/charts)
#     DEST         the mirror path of the images (…/ghcr/xbp-europe/ingress-nginx)
#     DEST_CHARTS  the mirror path of the chart (…/helmcharts)
#
# Verifying as registry.sh: VERIFY_KEY, or VERIFY_IDENTITY_REGEXP (production: release.yml on main or a
# release-v* branch) and VERIFY_ISSUER. REGISTRY_PLAIN_HTTP=1: local test registries. Needs git, crane, oras,
# cosign, jq, python3. Exit 0 when every release is mirrored (or nothing was new), 1 when one is not.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
die() { echo "ERROR: $*" >&2; exit 1; }
[ $# = 5 ] || { sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//' >&2; exit 2; }
REMOTE="$1"; PUBLIC="$2"; CHARTS="$3"; DEST="$4"; DEST_CHARTS="$5"
REG="$HERE/../registry/registry.sh"; GATE="$HERE/../release/gate.sh"; REV="$HERE/../release/revision.sh"
CRANE=(); ORAS=(); NET=()
if [ "${REGISTRY_PLAIN_HTTP:-0}" = 1 ]; then CRANE=(--insecure); ORAS=(--plain-http); NET=(--allow-http-registry); fi
if [ -n "${VERIFY_KEY:-}" ]; then signer=(--key "$VERIFY_KEY" --insecure-ignore-tlog)
elif [ -n "${VERIFY_IDENTITY_REGEXP:-}" ] && [ -n "${VERIFY_ISSUER:-}" ]; then
  signer=(--certificate-identity-regexp "$VERIFY_IDENTITY_REGEXP" --certificate-oidc-issuer "$VERIFY_ISSUER")
  export VERIFY_IDENTITY=""   # gate.sh and registry.sh take the regexp
else die "set VERIFY_KEY, or VERIFY_IDENTITY_REGEXP and VERIFY_ISSUER"; fi
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT

gate_verify() { # REPO INDEX -> the gate holds (gate.sh takes VERIFY_KEY or an exact identity; here the regexp too)
  if [ -n "${VERIFY_KEY:-}" ]; then "$GATE" verify "$1" "$2" >/dev/null; return; fi
  cosign verify-attestation "${signer[@]}" "${NET[@]}" --type https://github.com/XBP-Europe/ingress-nginx/attestation/gate/v1 \
    "$1@$2" >/dev/null 2>&1
}
chart_pred() { # REPO INDEX N -> the verified chart attestation's predicate of release N
  if [ -n "${VERIFY_KEY:-}" ]; then "$GATE" chart-verify "$1" "$2" "$3"; return; fi
  cosign verify-attestation "${signer[@]}" "${NET[@]}" --type https://github.com/XBP-Europe/ingress-nginx/attestation/chart/v1 \
    "$1@$2" 2>/dev/null | python3 -I -c '
import base64, json, sys
for line in sys.stdin:
    if line.strip():
        d = json.loads(line); st = json.loads(base64.b64decode(d["payload"])) if "payload" in d else d
        p = st.get("predicate", {})
        if p.get("index_digest") == sys.argv[1] and str(p.get("n")) == sys.argv[2]:
            print(json.dumps(p)); sys.exit(0)
sys.exit(1)' "$2" "$3"
}

tags="$(git ls-remote --tags --refs "$REMOTE" | sed 's#.*refs/tags/##')"
mapfile -t published < <(sed -n 's#^controller-v[0-9.]*-xbp\.\([0-9]\{1,\}\)$#\1#p' <<<"$tags" | sort -n |
  while read -r n; do grep -qx "xbp-withdrawn/$n" <<<"$tags" || echo "$n"; done)
[ "${#published[@]}" -gt 0 ] || { echo "no published release"; exit 0; }
mirror_one() { # N: steps 1-5 for release N (in a subshell with errexit: any failing command stops it)
  local n="$1"
  r="$W/record-$n.json"; "$REV" record "$REMOTE" "$n" > "$r"
  v="$(jq -r .controller_version "$r")"; ci="$(jq -r .index_digest "$r")"
  cgi="$(jq -r .certgen.index_digest "$r")"; cgt="$(jq -r .certgen.tag "$r")"
  # 1. the source
  "$REG" verify "$PUBLIC/controller" "$ci" >/dev/null || die "the source controller does not verify"
  gate_verify "$PUBLIC/controller" "$ci" || die "no gate attestation on the source controller"
  pred="$(chart_pred "$PUBLIC/controller" "$ci" "$n")" || die "no chart attestation of release $n on the source controller"
  cd_="$(jq -r .chart.digest <<<"$pred")"; cv="$(jq -r .chart.version <<<"$pred")"
  # 2. the copies
  "$REG" copy "$PUBLIC/controller" "$DEST/controller" "$ci" >/dev/null
  if ! crane "${CRANE[@]}" digest "$DEST/kube-webhook-certgen@$cgi" >/dev/null 2>&1; then
    "$REG" copy "$PUBLIC/kube-webhook-certgen" "$DEST/kube-webhook-certgen" "$cgi" >/dev/null
  fi
  "$REG" copy "$CHARTS/ingress-nginx" "$DEST_CHARTS/ingress-nginx" "$cd_" >/dev/null
  # 3. the tags, never moved
  "$REG" tag "$DEST/controller" "$ci" "$v-xbp.$n" >/dev/null
  "$REG" tag "$DEST/kube-webhook-certgen" "$cgi" "$cgt" >/dev/null
  "$REG" tag "$DEST_CHARTS/ingress-nginx" "$cd_" "$cv" >/dev/null
  # 4. verified in DEST
  "$REG" verify "$DEST/controller" "$ci" >/dev/null || die "the mirrored controller does not verify"
  "$REG" verify "$DEST/kube-webhook-certgen" "$cgi" >/dev/null || die "the mirrored certgen does not verify"
  gate_verify "$DEST/controller" "$ci" || die "the gate attestation did not come along"
  [ "$(chart_pred "$DEST/controller" "$ci" "$n" | jq -r .chart.digest)" = "$cd_" ] || die "the chart attestation did not come along"
  cosign verify "${signer[@]}" "${NET[@]}" "$DEST_CHARTS/ingress-nginx@$cd_" >/dev/null 2>&1 || die "the mirrored chart's signature does not verify"
  [ "$(crane "${CRANE[@]}" digest "$DEST/controller:$v-xbp.$n")" = "$ci" ] || die "the mirrored tag is not the record's digest"
  sets="{}"
  if [ "$(jq -r .kind "$r")" = refresh ]; then
    for arch in $(jq -r '.platform_digests | keys[]' "$r"); do
      d="$(jq -r --arg a "$arch" '.platform_digests[$a]' "$r")"; want="$(jq -r --arg a "$arch" '.apk_set_digests[$a]' "$r")"
      cosign verify-attestation "${signer[@]}" "${NET[@]}" --type slsaprovenance1 "$DEST/controller@$d" > "$W/prov" 2>/dev/null ||
        die "$arch: no provenance in DEST"
      bound="$(python3 -I -c '
import base64, json, sys
for line in open(sys.argv[1]):
  if line.strip():
      d = json.loads(line); st = json.loads(base64.b64decode(d["payload"])) if "payload" in d else d
      for dep in st["predicate"]["buildDefinition"]["resolvedDependencies"]:
          if dep.get("name") == "apk-set":
              print("sha256:" + dep["digest"]["sha256"])' "$W/prov" | sort -u)"
      [ "$bound" = "$want" ] || die "$arch: the provenance binds ${bound:-no} .apk set, the record $want"
      [ "$(oras manifest fetch "${ORAS[@]}" "$DEST/controller@$want" | jq -r .subject.digest)" = "$d" ] ||
        die "$arch: the .apk set $want is not in DEST for $d"
      sets="$(jq --arg a "$arch" --arg s "$want" '. + {($a): $s}' <<<"$sets")"
    done
  fi
  # 5. the mirror record, last
  jq -n --argjson n "$n" --arg v "$v" --arg ci "$ci" --arg cgi "$cgi" --arg cd "$cd_" --arg cv "$cv" \
    --arg k "$(jq -r .kind "$r")" --argjson sets "$sets" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --arg dest "$DEST" '{n: $n, kind: $k, version: $v, controller: $ci, certgen: $cgi, chart: {version: $cv, digest: $cd},
      apk_sets: $sets, destination: $dest, mirrored_at: $at,
      verified: ["signatures, SBOM and provenance per platform", "gate attestation", "chart attestation and signature",
                 "digests of the release record"]}' > "$W/mirror-record.json"
  (cd "$W" && oras push "${ORAS[@]}" --artifact-type application/vnd.xbp-europe.mirror-record.v1+json \
    "$DEST/mirror-record:xbp.$n" mirror-record.json >/dev/null)
  echo "release $n: mirrored and verified ($DEST/controller:$v-xbp.$n@$ci, chart $cv)"
}

failed=0
for n in "${published[@]}"; do
  if crane "${CRANE[@]}" digest "$DEST/mirror-record:xbp.$n" >/dev/null 2>&1; then echo "release $n: mirrored"; continue; fi
  echo "==> release $n"
  # not in an if: errexit does not apply in a condition, and a failed copy must stop this release
  set +e; (set -euo pipefail; mirror_one "$n"); rc=$?; set -e
  [ "$rc" = 0 ] || { echo "release $n: NOT mirrored" >&2; failed=1; }
done
exit "$failed"
