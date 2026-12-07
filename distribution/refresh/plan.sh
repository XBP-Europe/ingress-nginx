#!/usr/bin/env bash
# The baseline of an OS/GeoIP refresh (plan §8 os-refresh): the latest published, not withdrawn release of the
# commit's controller version, and per platform its published image and the original build a refresh starts
# from (label eu.xbp-europe.refresh-of; a refresh of a refresh starts again from the original build).
#
#   distribution/refresh/plan.sh REMOTE PUBLIC COMMIT > plan.json
#     REMOTE   the repository's git remote (release tags, xbp-rev/<N> records)
#     PUBLIC   the image packages (ghcr.io/xbp-europe/ingress-nginx)
#     COMMIT   whose TAG names the controller version
#
# plan.json: {version, n, record (the release record), published: {arch: digest}, original: {arch: digest},
# geoip_sha256 (the latest release's database)}; with no published release of the version yet:
# {version, n: null} (the first release of a version is a build, never a refresh). REGISTRY_PLAIN_HTTP=1: a
# local test registry. Needs git, crane, jq.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[ $# = 3 ] || { sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//' >&2; exit 2; }
REMOTE="$1"; PUBLIC="$2"; COMMIT="$3"
CRANE=(); if [ "${REGISTRY_PLAIN_HTTP:-0}" = 1 ]; then CRANE=(--insecure); fi
version="$(git show "$COMMIT:TAG" | tr -d '[:space:]')"
tags="$(git ls-remote --tags --refs "$REMOTE" | sed 's#.*refs/tags/##')"
n="$(sed -n "s#^controller-${version//./\\.}-xbp\.\([0-9]\{1,\}\)\$#\1#p" <<<"$tags" | sort -n |
  while read -r x; do grep -qx "xbp-withdrawn/$x" <<<"$tags" || echo "$x"; done | tail -1)"
if [ -z "$n" ]; then jq -n --arg v "$version" '{version: $v, n: null}'; exit 0; fi
rec="$("$HERE/../release/revision.sh" record "$REMOTE" "$n")"
declare -A orig
for arch in $(jq -r '.platform_digests | keys[]' <<<"$rec"); do
  d="$(jq -r --arg a "$arch" '.platform_digests[$a]' <<<"$rec")"
  of="$(crane "${CRANE[@]}" config "$PUBLIC/controller@$d" | jq -r '.config.Labels["eu.xbp-europe.refresh-of"] // empty')"
  orig[$arch]="${of:-$d}"
done
originals="$(for a in "${!orig[@]}"; do jq -n --arg a "$a" --arg d "${orig[$a]}" '{($a): $d}'; done | jq -s 'add')"
geoip="$(crane "${CRANE[@]}" config "$PUBLIC/controller@$(jq -r '.platform_digests | to_entries[0].value' <<<"$rec")" |
  jq -r '.config.Labels["eu.xbp-europe.geoip.sha256"] // empty')"
jq -n --arg v "$version" --argjson n "$n" --argjson r "$rec" --argjson o "$originals" --arg g "$geoip" \
  '{version: $v, n: $n, record: $r, published: $r.platform_digests, original: $o, geoip_sha256: $g}'
