#!/usr/bin/env bash
# The refresh guard, steps 1-4 (plan §9.5), on one platform image of a refresh: release.yml runs it on every
# staged refresh as part of the gate; the private ghcr.io pipeline's auto-follow runs it again, pinned by
# commit, on the mirrored digest.
#   1. the candidate's provenance verifies against the release workflow (VERIFY_*), and names the .apk set
#      (resolvedDependencies, name "apk-set"); that set is the referrer of exactly this candidate; it is
#      pulled by that digest, not by anything the candidate says;
#   2-4. guard.py on the baseline, the candidate and that set.
#
#   distribution/refresh/refresh-guard.sh BASELINE CANDIDATE ARCH GEOIP_SHA256 GEOIP_RELEASE GEOIP_URL > verdict.json
#
# BASELINE and CANDIDATE: <repository>@sha256:… platform images; the GeoIP database of the refresh (release.yml:
# its build record; auto-follow: the release record). Verifying as registry.sh: VERIFY_KEY, or VERIFY_IDENTITY (or
# VERIFY_IDENTITY_REGEXP) and VERIFY_ISSUER. REGISTRY_PLAIN_HTTP=1: a local test registry. Exit 0 pass,
# 3 manual, 1 fail, 2 usage. Needs cosign, oras, crane, jq, python3, openssl.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[ $# = 6 ] || { sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//' >&2; exit 2; }
BASE="$1"; CAND="$2"; ARCH="$3"
NET=(); ORAS=()
if [ "${REGISTRY_PLAIN_HTTP:-0}" = 1 ]; then NET=(--allow-http-registry); ORAS=(--plain-http); fi
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
step1() { # a fail verdict of step 1, as guard.py writes verdicts
  jq -n --arg b "$BASE" --arg c "$CAND" --arg f "$1" \
    '{baseline: $b, candidate: $c, verdict: "fail", findings: [{step: 1, class: "fail", finding: $f}]}'
  exit 1
}
if [ -n "${VERIFY_KEY:-}" ]; then signer=(--key "$VERIFY_KEY" --insecure-ignore-tlog)
elif [ -n "${VERIFY_IDENTITY:-}" ] && [ -n "${VERIFY_ISSUER:-}" ]; then
  signer=(--certificate-identity "$VERIFY_IDENTITY" --certificate-oidc-issuer "$VERIFY_ISSUER")
elif [ -n "${VERIFY_IDENTITY_REGEXP:-}" ] && [ -n "${VERIFY_ISSUER:-}" ]; then
  signer=(--certificate-identity-regexp "$VERIFY_IDENTITY_REGEXP" --certificate-oidc-issuer "$VERIFY_ISSUER")
else
  echo "set VERIFY_KEY, or VERIFY_IDENTITY (or VERIFY_IDENTITY_REGEXP) and VERIFY_ISSUER" >&2; exit 2
fi

# 1. the provenance, from our release workflow, and the .apk set it binds
cosign verify-attestation "${signer[@]}" "${NET[@]}" --type slsaprovenance1 "$CAND" > "$W/att" 2>/dev/null ||
  step1 "no provenance on $CAND from the release workflow"
set_ref="$(python3 -I -c '
import base64, json, sys
refs = set()
for line in open(sys.argv[1]):
    if line.strip():
        d = json.loads(line)
        st = json.loads(base64.b64decode(d["payload"])) if "payload" in d else d
        for dep in st.get("predicate", {}).get("buildDefinition", {}).get("resolvedDependencies", []):
            if dep.get("name") == "apk-set" and dep.get("digest", {}).get("sha256"):
                refs.add("sha256:" + dep["digest"]["sha256"])
print("\n".join(sorted(refs)))' "$W/att")"
[ "$(grep -c . <<<"$set_ref")" = 1 ] || step1 "the provenance of $CAND binds ${set_ref:-no} .apk set${set_ref:+s}: exactly one is needed"
repo="${CAND%@*}"
manifest="$(oras manifest fetch "${ORAS[@]}" "$repo@$set_ref" 2>/dev/null)" || step1 "the bound .apk set $set_ref is not in $repo"
[ "$(jq -r '.subject.digest // empty' <<<"$manifest")" = "${CAND#*@}" ] ||
  step1 "the bound .apk set $set_ref belongs to $(jq -r '.subject.digest // "no image"' <<<"$manifest"), not to ${CAND#*@}"
[ "$(jq -r '.artifactType // .config.mediaType' <<<"$manifest")" = application/vnd.xbp-europe.apk-set.v1+json ] ||
  step1 "$set_ref is no .apk set"
oras pull "${ORAS[@]}" -o "$W/set" "$repo@$set_ref" >/dev/null 2>&1 || step1 "cannot pull the .apk set $set_ref"

# 2-4. the guard
rc=0; python3 -I "$HERE/guard.py" "$BASE" "$CAND" "$W/set" "$ARCH" "$4" "$5" "$6" || rc=$?
exit "$rc"
