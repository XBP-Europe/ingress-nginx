#!/usr/bin/env bash
# What a weekly OS refresh would change on one architecture (plan §8 os-refresh): `apk upgrade --simulate` on
# the latest published image of the plan (pending: new since that release) and on the original build a refresh
# starts from (original_pending: what build-refresh.sh would install), and the original build's GeoIP database
# (build-refresh.sh has nothing to do when no package and not the database changed). decide.sh decides on the
# detections of every architecture.
#
#   distribution/refresh/detect.sh PLAN.json ARCH PUBLIC > detect-ARCH.json
#     PLAN.json  plan.sh's output
#     ARCH       amd64 | arm64 (on this architecture's runner)
#     PUBLIC     the image packages (ghcr.io/xbp-europe/ingress-nginx)
#
# detect-ARCH.json: {arch, published, original, pending: [lines], original_pending: [lines],
# original_geoip_sha256}; with no published release yet: {arch, published: null}. Fails when apk cannot tell
# (an image that does not pull, unreachable repositories: apk exits non-zero), never reporting that as
# "nothing pending". Needs docker, crane, jq.
set -euo pipefail
die() { echo "ERROR: $*" >&2; exit 1; }
[ $# = 3 ] || { sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//' >&2; exit 2; }
PLAN="$1"; ARCH="$2"; PUBLIC="$3"
[ -n "$(jq -r '.n // empty' "$PLAN")" ] || { jq -n --arg a "$ARCH" '{arch: $a, published: null}'; exit 0; }
pub="$(jq -r --arg a "$ARCH" '.published[$a] // empty' "$PLAN")"
orig="$(jq -r --arg a "$ARCH" '.original[$a] // empty' "$PLAN")"
[ -n "$pub" ] && [ -n "$orig" ] || die "the plan has no $ARCH image (published '$pub', original '$orig')"

simulate() { # IMAGE -> the package changes apk upgrade would make, one per line
  local out; out="$(mktemp)"
  if ! docker run --rm --user 0 --entrypoint sh "$1" -c 'apk upgrade --simulate --no-cache 2>&1' > "$out" 2>&1; then
    sed 's/^/  /' "$out" >&2; rm -f "$out"; die "apk upgrade --simulate failed on $1"
  fi
  grep -E '^\( *[0-9]+/[0-9]+\) (Upgrading|Installing|Purging|Downgrading)' "$out" || true
  rm -f "$out"
}
pending="$(simulate "$PUBLIC/controller@$pub")"
if [ "$orig" = "$pub" ]; then original_pending="$pending"; else original_pending="$(simulate "$PUBLIC/controller@$orig")"; fi
og="$(crane config "$PUBLIC/controller@$orig" | jq -r '.config.Labels["eu.xbp-europe.geoip.sha256"] // empty')" ||
  die "cannot read the config of $PUBLIC/controller@$orig"
[ -n "$og" ] || die "the original build $orig has no label eu.xbp-europe.geoip.sha256"
jq -n --arg a "$ARCH" --arg p "$pub" --arg o "$orig" --arg l "$pending" --arg ol "$original_pending" --arg g "$og" \
  '{arch: $a, published: $p, original: $o, pending: ($l | split("\n") | map(select(. != ""))),
    original_pending: ($ol | split("\n") | map(select(. != ""))), original_geoip_sha256: $g}'
