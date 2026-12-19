#!/usr/bin/env bash
# The GitHub Release of release N (plan §7 step 5), after publish.sh and the release tag (revision.sh
# published): made as a draft with the release notes, the release's OpenVEX document (vex-<N>.json from
# openvex.py, also attested on the public controller index: cosign attest --type openvex, once) (with changes.py's Compatibility and Security fixes
# sections; the checkout needs the history back to the previous release) and the signed release manifest (release-<N>.json from
# manifest.py, and its keyless Sigstore bundle release-<N>.json.sigstore.json, verified as the release
# workflow's before the upload), and published only when both assets are on it. With immutable releases on,
# publishing locks the assets and the tag, and GitHub attests the release (gh release verify).
# A published release is never changed (a recovery of N leaves its GitHub Release as it is); a draft that an
# earlier run left behind is deleted and made again.
#
#   github-release.sh RECORD N TAG CHART_VERSION CHART_DIGEST PUBLIC CHARTS
#
# Needs gh (GH_TOKEN with contents: write), cosign (keyless: the job's OIDC token; logged in to the registry
# with packages: write for the OpenVEX attestation), jq, python3, and
# GITHUB_REPOSITORY, SIGNER (the release workflow's certificate identity) and VERIFY_ISSUER. Exit 0 ok,
# 1 failed, 2 usage.
{  # parsed as a whole before it runs: bash reads a script while executing it, and editing a running
   # script made it execute shifted code
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
die() { echo "ERROR: $*" >&2; exit 1; }
[ $# = 7 ] || { sed -n '2,/^{  # parsed/p' "$0" | sed '$d; s/^# \{0,1\}//' >&2; exit 2; }
RECORD="$1"; N="$2"; TAG="$3"; CHART_VERSION="$4"; CHART_DIGEST="$5"; PUBLIC="$6"; CHARTS="$7"
[[ "$N" =~ ^[0-9]+$ ]] || die "N must be a number"
R="${GITHUB_REPOSITORY:?}"; : "${SIGNER:?}" "${VERIFY_ISSUER:?}"
for t in gh cosign jq python3; do command -v "$t" >/dev/null || die "missing tool: $t"; done
# the releases of TAG, drafts included (the tag endpoint does not return drafts)
releases() { gh api --paginate "repos/$R/releases?per_page=100" | jq -s --arg t "$TAG" '[.[][] | select(.tag_name == $t)]'; }

found="$(releases)"
if jq -e 'any(.[]; .draft | not)' <<<"$found" >/dev/null; then
  echo "the GitHub Release $TAG is published: left as it is"
  exit 0
fi
deleted="[]"   # the list can show these for a moment longer: never taken for the new draft below
for id in $(jq -r '.[].id' <<<"$found"); do
  gh api -X DELETE "repos/$R/releases/$id" >/dev/null || die "cannot delete the draft $id of $TAG"
  deleted="$(jq -c --argjson i "$id" '. + [$i]' <<<"$deleted")"
  echo "deleted the draft $id of $TAG an earlier run left"
done

W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
M="$W/release-$N.json"
"$HERE/changes.py" "${REMOTE:-origin}" "$N" > "$W/changes.json" || die "cannot work out the changes since the previous release"
# the Trivy reports of this run (KNOWN_REPORTS: its build-* or refresh-* artifacts, one per platform), for the
# notes' Known issues; a recovery run has none (it builds nothing): its notes have none, the daily check's issue lists them
known=()
if [ -n "${KNOWN_REPORTS:-}" ] && [ -d "$KNOWN_REPORTS" ]; then
  mapfile -t known < <(find "$KNOWN_REPORTS" -name trivy-report.json | sort)
fi
"$HERE/release-notes.py" "$RECORD" "$N" "$CHART_VERSION" "$CHART_DIGEST" "$PUBLIC" "$CHARTS" "$W/changes.json" \
  "${known[@]}" > "$W/notes.md"
"$HERE/manifest.py" "$RECORD" "$N" "$TAG" "$CHART_VERSION" "$CHART_DIGEST" "$PUBLIC" "$CHARTS" > "$M"
cosign sign-blob --yes --bundle "$M.sigstore.json" "$M" >/dev/null 2>&1 || die "cannot sign $M"
cosign verify-blob --bundle "$M.sigstore.json" --certificate-identity "$SIGNER" \
  --certificate-oidc-issuer "$VERIFY_ISSUER" "$M" >/dev/null 2>&1 || die "the signature of $M does not verify as $SIGNER"
echo "release-$N.json signed and verified"
V="$W/vex-$N.json"
"$HERE/openvex.py" "$RECORD" "$N" "$W/changes.json" "$PUBLIC" > "$V" || die "cannot make the OpenVEX document"
ctrl="$PUBLIC/controller@$(jq -r .index_digest "$RECORD")"
if cosign verify-attestation --type openvex --certificate-identity "$SIGNER" --certificate-oidc-issuer "$VERIFY_ISSUER" \
     "$ctrl" >/dev/null 2>&1; then
  echo "$ctrl has its OpenVEX attestation already"
else
  cosign attest --yes --type openvex --predicate "$V" "$ctrl" >/dev/null 2>&1 || die "cannot attest the OpenVEX document on $ctrl"
  echo "OpenVEX ($(jq '.statements | length' "$V") statements) attested on $ctrl"
fi

gh release create "$TAG" -R "$R" --draft --verify-tag --title "$TAG" --notes-file "$W/notes.md" \
  "$M" "$M.sigstore.json" "$V" >/dev/null || die "cannot create the draft of $TAG"
# the list of releases shows a new draft only after a moment (release 17: not yet in the call right after the
# creation, there seconds later), and a draft deleted above for a moment longer; so do its assets: asked again
# for up to 30 s, a deleted draft never taken; a failed call (5xx, rate limit) is one more attempt
want="release-$N.json release-$N.json.sigstore.json vex-$N.json"
id=""; assets=""
for _ in $(seq 1 10); do
  id="$(releases | jq -r --argjson d "$deleted" '[.[] | select(.draft and (.id as $i | $d | index([$i]) | not))]
    | if length == 1 then .[0].id else empty end' || true)"
  if [[ "$id" =~ ^[0-9]+$ ]]; then
    assets="$(gh api "repos/$R/releases/$id/assets" -q '[.[].name] | sort | join(" ")' || true)"
    [ "$assets" != "$want" ] || break
  fi
  sleep 3
done
[[ "$id" =~ ^[0-9]+$ ]] || die "not one draft of $TAG after creating it"
[ "$assets" = "$want" ] || die "the draft $id of $TAG has the assets '$assets'"
gh api -X PATCH "repos/$R/releases/$id" -F draft=false >/dev/null || die "cannot publish the draft of $TAG"
echo "published the GitHub Release $TAG: $(gh api "repos/$R/releases/$id" -q '"draft \(.draft), immutable \(.immutable)"')"
exit
}
