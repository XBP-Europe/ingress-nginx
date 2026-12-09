#!/usr/bin/env bash
# Whether the weekly OS refresh starts a refresh (plan §8 os-refresh), from detect.sh's detection on every
# architecture and DB-IP's current database:
#   - something is new: a pending package change on any architecture since the latest release, or a GeoIP
#     database other than that release's;
#   - and every architecture can be refreshed: release.yml builds a refresh of each original build, and
#     build-refresh.sh has nothing to do on one with no package change and its own database. When only some
#     can, the refresh waits (a package Alpine has not built for every architecture yet) and says which.
#
#   distribution/refresh/decide.sh PLAN.json DBIP_SHA256 DETECT.json...   (one per architecture of the plan)
#
# Prints {refresh, n, version, geoip_changed, pending, arches: {arch: {pending, original_pending, geoip}},
# waiting: [arches that cannot be refreshed], reason}. Fails when an architecture's detection is missing.
set -euo pipefail
die() { echo "ERROR: $*" >&2; exit 1; }
[ $# -ge 2 ] || { sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//' >&2; exit 2; }
PLAN="$1"; DBIP="$2"; shift 2
[[ "$DBIP" =~ ^[0-9a-f]{64}$ ]] || die "DBIP_SHA256 '$DBIP' is not a sha256"
if [ -z "$(jq -r '.n // empty' "$PLAN")" ]; then
  jq -n --slurpfile p "$PLAN" '{refresh: false, n: null, version: $p[0].version, reason: "no published release yet"}'
  exit 0
fi
want="$(jq -r '.published | keys[]' "$PLAN" | sort | tr '\n' ' ')"
got="$( [ $# = 0 ] || jq -r .arch "$@" | sort | tr '\n' ' ')"
[ "$want" = "$got" ] || die "detections of '${got% }' for the architectures '${want% }'"
jq -s --slurpfile p "$PLAN" --arg dbip "$DBIP" '
  ($p[0].geoip_sha256 != $dbip) as $geo
  | (map({key: .arch, value: {pending: (.pending | length), original_pending: (.original_pending | length),
                              geoip: (.original_geoip_sha256 != $dbip)}}) | from_entries) as $a
  | ([$a[] | .pending] | add) as $pending
  | [$a | to_entries[] | select(.value.original_pending == 0 and (.value.geoip | not)) | .key] as $waiting
  | (($pending > 0) or $geo) as $new
  | {refresh: ($new and ($waiting | length) == 0), n: $p[0].n, version: $p[0].version, geoip_changed: $geo,
     pending: $pending, arches: $a, waiting: (if $new then $waiting else [] end),
     reason: (if ($new | not) then "nothing new since the latest release"
              elif ($waiting | length) > 0 then "waiting: nothing to refresh on \($waiting | join(", ")) yet"
              elif $geo then "a new GeoIP database" else "pending package changes" end)}' "$@"
