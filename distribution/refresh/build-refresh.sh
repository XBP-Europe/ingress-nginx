#!/usr/bin/env bash
# Build an OS/GeoIP refresh of a released build (plan §8 os-refresh, §9.5): exactly one layer appended to the
# original build, by digest, no rebuild and no compile, and no Dockerfile:
#   - `apk upgrade --no-cache` as root in a throwaway container of the baseline, and the current DB-IP database
#     (geoip/fetch-dbip.sh) installed over the baseline's, with the baseline's owner and mode;
#   - the container's filesystem diff (docker diff, docker export) becomes the one layer: added and changed
#     paths, whiteouts for deleted ones; apk's lock and /var/log/apk.log are left out (refresh.py layer);
#   - the image: the baseline's manifest and config with that layer, one history entry, its diff_id and exactly
#     the refresh labels (eu.xbp-europe.refresh-of and org.opencontainers.image.base.digest: the baseline's
#     digest; eu.xbp-europe.geoip.release/sha256), pushed by digest next to the baseline;
#   - its .apk set: the exact packages it installed (apk fetch of the upgraded and added versions), with
#     apk-set.json, attached to the refreshed digest as an OCI artifact (oras attach) (the provenance binds its
#     digest, plan §7 step 1).
# The refresh guard (refresh-guard.sh) is the specification this must meet.
#
#   distribution/refresh/build-refresh.sh BASELINE ARCH REPO TAG REPORT_DIR
#     BASELINE    the original build's platform image, <repository>@sha256:… (never a refresh: a refresh of a
#                 refresh starts again from the original build)
#     ARCH        amd64 | arm64 (on this architecture's runner)
#     REPO        where the refreshed image and its .apk set go (the staging package of the baseline's image)
#     TAG         its staging tag
#     REPORT_DIR  build.json (kind refresh: baseline, refreshed digest, layer, package changes, the .apk set,
#                 the GeoIP database) and the .apk files
# Prints "nothing to refresh" and exits 0 without pushing when no package and not the database changed.
# REGISTRY_PLAIN_HTTP=1: a local test registry; GEOIP_DIR: the tests' database instead of DB-IP's current one
# (GeoLite2-Country.mmdb, DBIP-LICENSE.txt, dbip.env as geoip/fetch-dbip.sh writes them). Needs docker, crane,
# oras, jq, python3.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
die() { echo "ERROR: $*" >&2; exit 1; }
step() { printf '\n==> %s\n' "$*"; }
# a registry's error, fit for a public log: its last lines, with bearer/basic credentials, GitHub tokens, JWTs and
# token=/password=/secret= values replaced (a tool once printed a credential helper's token in an error)
redact() {
  tail -n 3 | sed -E 's/(Bearer|Basic|bearer|basic)[ =]+[A-Za-z0-9._~+/=-]+/\1 [redacted]/g;
    s/gh[pousr]_[A-Za-z0-9]{20,}/[redacted]/g; s/eyJ[A-Za-z0-9._-]{20,}/[redacted]/g;
    s/((token|password|secret)["]?[=:][ ]*["]?)[^"&, ]+/\1[redacted]/Ig'
}
[ $# = 5 ] || { sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//' >&2; exit 2; }
BASE="$1"; ARCH="$2"; REPO="$3"; TAG="$4"; RD="$5"
[[ "$BASE" =~ ^[^@]+@sha256:[0-9a-f]{64}$ ]] || die "BASELINE must be <repository>@sha256:<64 hex>"
case "$ARCH" in amd64|arm64) ;; *) die "ARCH must be amd64 or arm64" ;; esac
CRANE=(); ORAS=()
if [ "${REGISTRY_PLAIN_HTTP:-0}" = 1 ]; then CRANE=(--insecure); ORAS=(--plain-http); fi
mkdir -p "$RD"; RD="$(cd "$RD" && pwd)"
W="$(mktemp -d)"; C="xbp-refresh-$$"
# shellcheck disable=SC2317  # called by the trap
cleanup() { docker rm -f "$C" >/dev/null 2>&1 || true; docker run --rm -v "$W:/w" --entrypoint sh "$BASE" -c 'rm -rf /w/*' >/dev/null 2>&1 || true; rm -rf "$W"; }
trap cleanup EXIT

step "the baseline $BASE"
docker pull -q "$BASE" >/dev/null || die "cannot pull $BASE"
[ "$(docker image inspect -f '{{.Os}}/{{.Architecture}}' "$BASE")" = "linux/$ARCH" ] || die "$BASE is not linux/$ARCH"
of="$(docker image inspect -f '{{index .Config.Labels "eu.xbp-europe.refresh-of"}}' "$BASE")"
[ -z "$of" ] || die "$BASE is a refresh of $of: refresh the original build"
crane "${CRANE[@]}" manifest "$BASE" > "$W/base-manifest.json"; crane "${CRANE[@]}" config "$BASE" > "$W/base-config.json"
jq -e 'has("layers")' "$W/base-manifest.json" >/dev/null || die "$BASE is not a platform image"
old_geoip="$(jq -r '.config.Labels["eu.xbp-europe.geoip.sha256"] // empty' "$W/base-config.json")"

step "the current GeoIP database"
mkdir -p "$W/geoip"
if [ -n "${GEOIP_DIR:-}" ]; then  # the tests: a fixed database, its license and dbip.env
  cp "$GEOIP_DIR/GeoLite2-Country.mmdb" "$GEOIP_DIR/DBIP-LICENSE.txt" "$GEOIP_DIR/dbip.env" "$W/geoip/"
else
  "$HERE/../geoip/fetch-dbip.sh" "$W/geoip" >&2 || die "GeoIP database download failed"
fi
# shellcheck disable=SC1091
. "$W/geoip/dbip.env"
echo "DB-IP $DBIP_RELEASE (sha256 ${DBIP_SHA256:0:12}); the baseline's: ${old_geoip:0:12}"

step "apk upgrade in a throwaway container of the baseline"
mkdir -p "$W/out"; chmod 0777 "$W/out"
# apk's cache directory is a tmpfs for the run: the build's leftover APKINDEX files stay as they are, neither
# rewritten nor deleted (deletion markers), and nothing apk caches lands in the layer
docker create --name "$C" --platform "linux/$ARCH" --user 0 --entrypoint sh --tmpfs /var/cache/apk \
  -v "$W/geoip:/xbp-geoip:ro" -v "$W/out:/xbp-out" "$BASE" -c '
    set -e
    apk info -v | sort > /xbp-out/before.txt
    apk upgrade --no-cache > /xbp-out/upgrade.log 2>&1 || { cat /xbp-out/upgrade.log; exit 1; }
    apk info -v | sort > /xbp-out/after.txt
    d=/etc/ingress-controller/geoip
    for f in GeoLite2-Country.mmdb DBIP-LICENSE.txt; do
      if [ -e "$d/$f" ]; then set -- $(stat -c "%u %g %a" "$d/$f"); else set -- 0 0 644; fi
      install -o "$1" -g "$2" -m "$3" "/xbp-geoip/$f" "$d/$f"
    done' >/dev/null
docker start -a "$C" >&2 || die "the refresh container failed"
docker diff "$C" > "$W/diff.txt"
python3 -I - "$W/out/before.txt" "$W/out/after.txt" > "$W/packages.json" <<'PKGS'
import json, re, sys
def pkgs(f):
    out = {}
    for line in open(f):
        m = re.match(r"^(.+)-([^-]+-r\d+)$", line.strip())
        if m:
            out[m.group(1)] = m.group(2)
    return out
b, a = pkgs(sys.argv[1]), pkgs(sys.argv[2])
print(json.dumps({"upgraded": {n: [b[n], a[n]] for n in sorted(a) if n in b and a[n] != b[n]},
                  "added": {n: a[n] for n in sorted(a) if n not in b},
                  "removed": {n: b[n] for n in sorted(b) if n not in a}}, indent=2, sort_keys=True))
PKGS
changes="$(jq '(.upgraded | length) + (.added | length) + (.removed | length)' "$W/packages.json")"
echo "package changes: $(jq -c . "$W/packages.json")"
if [ "$changes" = 0 ] && [ "$DBIP_SHA256" = "$old_geoip" ]; then echo "nothing to refresh"; exit 0; fi

step "the refresh layer"
docker export "$C" | python3 -I "$HERE/refresh.py" layer "$W/diff.txt" /xbp-geoip /xbp-out /lib/apk/db/lock /var/log/apk.log \
  > "$W/layer.tar.gz" 2> "$W/layer.txt" || { cat "$W/layer.txt" >&2; die "cannot make the refresh layer"; }
cat "$W/layer.txt"
DIFFID="$(sed -n 's/.*diffid=\([^ ]*\).*/\1/p' "$W/layer.txt")"; LAYER="$(sed -n 's/.*digest=\([^ ]*\).*/\1/p' "$W/layer.txt")"

step "the refreshed image"
base_digest="${BASE#*@}"
labels="$(jq -n --arg b "$base_digest" --arg r "$DBIP_RELEASE" --arg s "$DBIP_SHA256" '{
  "eu.xbp-europe.refresh-of": $b, "org.opencontainers.image.base.digest": $b,
  "eu.xbp-europe.geoip.release": $r, "eu.xbp-europe.geoip.sha256": $s}')"
by="xbp-europe refresh of $base_digest: apk upgrade ($changes package changes), DB-IP $DBIP_RELEASE"
python3 -I "$HERE/refresh.py" image "$W/base-manifest.json" "$W/base-config.json" "$W/layer.tar.gz" "$DIFFID" \
  "$labels" "$by" "$W" > "$W/digest"
NEW="$(cat "$W/digest")"
# the baseline into $REPO from a local copy (OCI layout), not crane copy: a copy within one registry mounts the
# blobs from the source repository, and ghcr.io refuses that into a package that does not exist yet (staging is
# deleted after every release, release/delete-staging.sh; see build-ingress-nginx.sh push_image). Both
# architectures' jobs push into that package at once, the first push creates it, and a push can fail meanwhile
# (2026-12-28, 16 s after the other job created the package): a failed copy is tried again, its error shown redacted
n="${COPY_ATTEMPTS:-5}"
for i in $(seq 1 "$n"); do
  if [ -e "$W/baseline/index.json" ] || out="$(crane "${CRANE[@]}" pull --format=oci "$BASE" "$W/baseline" 2>&1 >/dev/null)"; then
    out="$(crane "${CRANE[@]}" push "$W/baseline" "$REPO@$base_digest" 2>&1 >/dev/null)" && break
  else
    rm -rf "$W/baseline"
  fi
  echo "copying the baseline into $REPO: attempt $i of $n failed: $(redact <<< "$out" | tr '\n' ' ')" >&2
  [ "$i" = "$n" ] && die "cannot copy the baseline into $REPO ($n attempts)"
  sleep "$((i * ${COPY_RETRY_SECONDS:-15}))"
done
oras blob push "${ORAS[@]}" "$REPO@$LAYER" "$W/layer.tar.gz" >/dev/null || die "cannot push the layer"
oras blob push "${ORAS[@]}" "$REPO@sha256:$(sha256sum "$W/config.json" | cut -d' ' -f1)" "$W/config.json" >/dev/null ||
  die "cannot push the config"
oras manifest push "${ORAS[@]}" --media-type "$(jq -r .mediaType "$W/base-manifest.json")" "$REPO:$TAG" "$W/manifest.json" >/dev/null ||
  die "cannot push the manifest"
[ "$(crane "${CRANE[@]}" digest "$REPO:$TAG")" = "$NEW" ] || die "$REPO:$TAG is not $NEW"
echo "refreshed: $REPO@$NEW"

step "the .apk set: the exact packages installed"
mapfile -t want < <(jq -r '(.upgraded | to_entries[] | "\(.key)-\(.value[1])"), (.added | to_entries[] | "\(.key)-\(.value)")' "$W/packages.json")
mkdir -p "$RD/apk-set"; chmod 0777 "$RD/apk-set"
if [ "${#want[@]}" -gt 0 ]; then
  names=("${want[@]%-*-r*}")
  docker run --rm --platform "linux/$ARCH" --user 0 -v "$RD/apk-set:/xbp-set" --entrypoint sh "$BASE" \
    -c 'apk fetch --no-cache -o /xbp-set "$@" >/dev/null && chmod a+r /xbp-set/*.apk' sh "${names[@]}" ||
    die "cannot fetch the installed packages"
fi
got="$(cd "$RD/apk-set" && for f in *.apk; do if [ -e "$f" ]; then echo "${f%.apk}"; fi; done | sort)"
[ "$got" = "$(printf '%s\n' "${want[@]}" | grep . | sort)" ] ||
  die "the fetched packages are not the installed versions (a newer one appeared?): $got"
(cd "$RD/apk-set" && for f in *.apk; do [ -e "$f" ] || continue; jq -n --arg f "$f" --arg s "$(sha256sum "$f" | cut -d' ' -f1)" '{file: $f, sha256: $s}'; done) |
  jq -s '{packages: .}' > "$RD/apk-set/apk-set.json"
# the files by name: a GeoIP-only refresh installs no package (its .apk set is apk-set.json alone), and an
# unmatched ./*.apk would be passed literally
mapfile -t apks < <(cd "$RD/apk-set" && for f in *.apk; do if [ -e "$f" ]; then echo "./$f"; fi; done)
(cd "$RD/apk-set" && oras attach "${ORAS[@]}" --artifact-type application/vnd.xbp-europe.apk-set.v1+json \
  "$REPO@$NEW" apk-set.json "${apks[@]}" > "$W/push.txt" 2>&1) ||
  { cat "$W/push.txt" >&2; die "cannot push the .apk set"; }
SET="$(sed -n 's/^Digest: //p' "$W/push.txt")"
echo ".apk set: $REPO@$SET ($(jq '.packages | length' "$RD/apk-set/apk-set.json") packages)"

jq -n --arg arch "$ARCH" --arg base "$BASE" --arg repo "$REPO" --arg tag "$TAG" --arg d "$NEW" --arg layer "$LAYER" \
  --arg diffid "$DIFFID" --arg set "$SET" --arg r "$DBIP_RELEASE" --arg s "$DBIP_SHA256" --arg u "$DBIP_URL" \
  --slurpfile p "$W/packages.json" '{kind: "refresh", arch: $arch, baseline: $base,
    refresh: {repository: $repo, tag: $tag, digest: $d}, layer: {digest: $layer, diff_id: $diffid},
    packages: $p[0], apk_set: {digest: $set}, geoip: {release: $r, sha256: $s, url: $u}}' > "$RD/build.json"
echo "build record: $RD/build.json"
