#!/usr/bin/env bash
# The publication of a release (plan §7 step 5): exactly the digests of xbp-rev/<N>'s record and the chart its
# chart attestation names, copied from staging to the public packages with every signature and attestation,
# signed there, tagged, verified as production verifies them (plan §9.1), and only then the moving tag moved,
# forward only.
# Idempotent (plan §7 step 7): a copy or tag that exists with the same digest is skipped; a release tag on
# another digest stops the run (registry.sh tag). It never builds and never picks another digest.
#
#   publish.sh RECORD N CHART_REF CHART_VERSION PUBLIC CHARTS
#     RECORD         the release record of N (revision.sh record)
#     CHART_REF      the staged chart by digest (<repository>@sha256:…), from the chart attestation
#     CHART_VERSION  its version, from the chart attestation
#     PUBLIC         the image packages (ghcr.io/xbp-europe/ingress-nginx: controller, nginx, kube-webhook-certgen)
#     CHARTS         the chart repository (ghcr.io/xbp-europe/charts: ingress-nginx)
#
# Tags: controller v<version>-xbp.<N> and v<version>-xbp.<N>-nginx-<v>-modsec-<v>-go-<v> (same digest), nginx
# v<base version>-xbp.<N>, certgen <its tag> when this release publishes it, the chart <CHART_VERSION>; last the
# moving controller:v<version>, to N only when no release of that version above N is published (a recovery of
# an older N, or an older N published late, leaves it on the newest). The release tag (revision.sh published)
# and the GitHub Release follow in release.yml, after this.
# Signing as stage.sh (keyless, or SIGN_KEY + SIGNING_CONFIG); verifying as registry.sh (VERIFY_KEY, or
# VERIFY_IDENTITY + VERIFY_ISSUER; a reused certgen with VERIFY_IDENTITY_REGEXP). REGISTRY_PLAIN_HTTP=1: a local
# test registry. Needs crane, oras, cosign, jq. Exit 0 ok, 1 failed, 2 usage.
{  # parsed as a whole before it runs: bash reads a script while executing it, and editing a running
   # script made it execute shifted code
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
die() { echo "ERROR: $*" >&2; exit 1; }
step() { printf '\n==> %s\n' "$*"; }
[ $# = 6 ] || { sed -n '2,/^{  # parsed/p' "$0" | sed '$d; s/^# \{0,1\}//' >&2; exit 2; }
RECORD="$1"; N="$2"; CHART_REF="$3"; CHART_VERSION="$4"; PUBLIC="$5"; CHARTS="$6"
[[ "$N" =~ ^[0-9]+$ ]] || die "N must be a number"
[[ "$CHART_REF" =~ ^[^@]+@sha256:[0-9a-f]{64}$ ]] || die "CHART_REF must be <repository>@sha256:<64 hex>"
for t in crane oras cosign jq; do command -v "$t" >/dev/null || die "missing tool: $t"; done
REG="$HERE/../registry/registry.sh"; GATE="$HERE/gate.sh"
SIGN=(--yes); NET=(); CRANE=()
if [ "${REGISTRY_PLAIN_HTTP:-0}" = 1 ]; then NET=(--allow-http-registry); CRANE=(--insecure); fi
if [ -n "${SIGN_KEY:-}" ]; then SIGN+=(--key "$SIGN_KEY" --signing-config "${SIGNING_CONFIG:?SIGN_KEY needs SIGNING_CONFIG}"); fi
r() { jq -r "$1" "$RECORD"; }
V="$(r .controller_version)"; CI="$(r .index_digest)"; BI="$(r .base.index_digest)"; BV="$(r .base.version)"
CGI="$(r .certgen.index_digest)"; CGT="$(r .certgen.tag)"; CG_NEW="$(r .certgen.published_by_this_release)"
DESC="$V-xbp.$N-nginx-$(r .versions.nginx)-modsec-$(r .versions.modsecurity)-go-$(r .versions.go)"
[[ "$DESC" =~ ^v[0-9.]+-xbp\.[0-9]+-nginx-[0-9.]+-modsec-[0-9.]+-go-[0-9.]+$ ]] || die "the record lacks the versions for $DESC"
CHART_DIGEST="${CHART_REF##*@}"

step "preconditions, on the staged digests: the gate, and the chart attestation of release $N naming this chart"
"$GATE" verify "$(r .staged_in)" "$CI" >/dev/null || die "no gate on the staged $CI"
echo "gate attestation ok: $CI"
pred="$("$GATE" chart-verify "$(r .staged_in)" "$CI" "$N")" || die "no chart attestation of release $N on the staged $CI"
jq -e --arg d "$CHART_DIGEST" --arg v "$CHART_VERSION" '.chart.digest == $d and .chart.version == $v' <<<"$pred" >/dev/null ||
  die "the chart attestation of release $N names $(jq -r '.chart.version + "@" + .chart.digest' <<<"$pred"), not $CHART_VERSION@$CHART_DIGEST"
echo "chart attestation ok: release $N, chart $CHART_VERSION@$CHART_DIGEST"

step "copy the record's digests, with every signature and attestation"
"$REG" copy "$(r .staged_in)" "$PUBLIC/controller" "$CI"
"$REG" copy "$(r .base.staged_in)" "$PUBLIC/nginx" "$BI"
if [ "$CG_NEW" = true ]; then
  "$REG" copy "$(r .certgen.staged_in)" "$PUBLIC/kube-webhook-certgen" "$CGI"
else
  echo "certgen $CGT: published by an earlier release, reused"
fi
"$REG" copy "${CHART_REF%@*}" "$CHARTS/ingress-nginx" "$CHART_DIGEST"

step "sign the public indexes and the chart"
sign() { cosign sign "${SIGN[@]}" "${NET[@]}" "$1" >/dev/null 2>&1 || die "cannot sign $1"; echo "signed $1"; }
sign "$PUBLIC/controller@$CI"; sign "$PUBLIC/nginx@$BI"
[ "$CG_NEW" != true ] || sign "$PUBLIC/kube-webhook-certgen@$CGI"
sign "$CHARTS/ingress-nginx@$CHART_DIGEST"

step "tags (release tags never move)"
"$REG" tag "$PUBLIC/controller" "$CI" "$V-xbp.$N"
"$REG" tag "$PUBLIC/controller" "$CI" "$DESC"
"$REG" tag "$PUBLIC/nginx" "$BI" "$BV-xbp.$N"
[ "$CG_NEW" != true ] || "$REG" tag "$PUBLIC/kube-webhook-certgen" "$CGI" "$CGT"
"$REG" tag "$CHARTS/ingress-nginx" "$CHART_DIGEST" "$CHART_VERSION"

step "verify the public copies"
"$REG" verify "$PUBLIC/controller" "$CI"
"$REG" verify "$PUBLIC/nginx" "$BI"
if [ "$CG_NEW" = true ] || [ -n "${VERIFY_KEY:-}" ]; then
  "$REG" verify "$PUBLIC/kube-webhook-certgen" "$CGI"
else
  VERIFY_IDENTITY="" "$REG" verify "$PUBLIC/kube-webhook-certgen" "$CGI"
fi
"$GATE" verify "$PUBLIC/controller" "$CI" >/dev/null && echo "gate attestation ok: $CI"
"$GATE" chart-verify "$PUBLIC/controller" "$CI" "$N" | jq -e --arg d "$CHART_DIGEST" '.chart.digest == $d' >/dev/null ||
  die "the chart attestation of release $N does not name the chart $CHART_DIGEST"
echo "chart attestation ok: release $N, chart $CHART_DIGEST"
if [ -n "${VERIFY_KEY:-}" ]; then signer=(--key "$VERIFY_KEY" --insecure-ignore-tlog)
else signer=(--certificate-identity "${VERIFY_IDENTITY:?}" --certificate-oidc-issuer "${VERIFY_ISSUER:?}"); fi
cosign verify "${signer[@]}" "${NET[@]}" "$CHARTS/ingress-nginx@$CHART_DIGEST" >/dev/null 2>&1 ||
  die "no valid signature on the chart $CHARTS/ingress-nginx@$CHART_DIGEST"
echo "chart signature ok: $CHART_VERSION"
[ "$(crane "${CRANE[@]}" digest "$PUBLIC/controller:$V-xbp.$N")" = "$CI" ] || die "$PUBLIC/controller:$V-xbp.$N is not $CI"

step "the moving tag (forward only)"
# the newest published release of V: the highest N among the release tags <V>-xbp.<N> (this one's included)
newest="$(crane "${CRANE[@]}" ls "$PUBLIC/controller" | awk -v p="$V-xbp." '
  index($0, p) == 1 { n = substr($0, length(p) + 1); if (n ~ /^[0-9]+$/ && n + 0 > m) m = n + 0 }
  END { if (m) print m }')" || die "cannot list the tags of $PUBLIC/controller"
[ -n "$newest" ] && [ "$newest" -ge "$N" ] || die "no release tag $V-xbp.$N among the tags of $PUBLIC/controller"
if [ "$newest" -gt "$N" ]; then
  echo "the moving tag stays: release $newest of $V is newer than $N ($PUBLIC/controller:$V is $(crane "${CRANE[@]}" digest "$PUBLIC/controller:$V" 2>/dev/null || echo unset))"
else
  "$REG" move-tag "$PUBLIC/controller" "$CI" "$V"
fi
echo "PUBLISHED release $N: $PUBLIC/controller:$V-xbp.$N@$CI, chart $CHARTS/ingress-nginx:$CHART_VERSION@$CHART_DIGEST"
exit
}
