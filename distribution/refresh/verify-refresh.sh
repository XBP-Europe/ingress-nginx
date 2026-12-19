#!/usr/bin/env bash
# The refreshed image's own checks (plan §8, the refresh gate), on this architecture's runner:
#   - what it reports is the baseline's: the controller's release, build and repository, nginx's and
#     libmodsecurity's versions (a refresh never changes the build);
#   - GeoIP lookups with its database (geoip/check-lookup.sh);
#   - nginx -t on the snapshot of the baseline's source commit (smoke/nginx-t-snapshot.sh);
#   - the image as intended (image-manifest.sh with the source commit's build.sh): the refreshed packages
#     brought no setuid/setgid or world-writable file and kept the capabilities;
#   - Trivy: no fixable HIGH/CRITICAL finding in its OS packages (what a refresh can fix; findings in the Go
#     binaries need a rebuild and are reported only), and the CycloneDX SBOM for the attestation.
#
#   distribution/refresh/verify-refresh.sh BASELINE REFRESHED SOURCE_COMMIT REPORT_DIR
# Writes REPORT_DIR/trivy-report.json and sbom.cdx.json. Needs docker, git, python3.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(git -C "$HERE" rev-parse --show-toplevel)"
die() { echo "ERROR: $*" >&2; exit 1; }
[ $# = 4 ] || { sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//' >&2; exit 2; }
BASE="$1"; NEW="$2"; SRC="$3"; RD="$4"
mkdir -p "$RD"; RD="$(cd "$RD" && pwd)"
TRIVY_IMAGE="$(sed -n 's/^TRIVY_IMAGE=//p' "$HERE/../build-ingress-nginx.sh")"
"$HERE/../registry/verify-trivy.sh" "$TRIVY_IMAGE" >&2 || exit 1   # signed by Aqua's release workflow
docker pull -q "$BASE" >/dev/null; docker pull -q "$NEW" >/dev/null

reports() { # IMAGE -> what the build reports
  docker run --rm --entrypoint /nginx-ingress-controller "$1" --version 2>&1 | grep -E 'Release|Build|Repository' | tr -s ' '
  docker run --rm --entrypoint nginx "$1" -v 2>&1
  docker run --rm --entrypoint sh "$1" -c 'grep -aom1 "ModSecurity v3\.[0-9.]*[0-9]" /usr/local/modsecurity/lib/libmodsecurity.so.3'
}
b="$(reports "$BASE")"; n="$(reports "$NEW")"
if [ -z "$b" ] || [ "$b" != "$n" ]; then die "the refresh reports another build:"$'\n'"$b"$'\n'"--"$'\n'"$n"; fi
echo "unchanged: $(tr '\n' ';' <<<"$n")"

DOCKER_PLATFORM="linux/$(docker image inspect -f '{{.Architecture}}' "$NEW")"; export DOCKER_PLATFORM
"$HERE/../geoip/check-lookup.sh" "$NEW" || die "GeoIP lookups failed"
W="$(mktemp -d -p "$REPO/distribution/smoke")"; trap 'rm -rf "$W"' EXIT
git -C "$REPO" show "$SRC:distribution/smoke/snapshots/nginx.conf" > "$W/nginx.conf" || die "no snapshot in $SRC"
"$HERE/../smoke/nginx-t-snapshot.sh" "$NEW" "$W/nginx.conf" || die "nginx -t rejects the snapshot of ${SRC:0:12}"
git -C "$REPO" show "$SRC:images/nginx/rootfs/build.sh" > "$W/build.sh" || die "no build.sh in $SRC"
"$HERE/../image-manifest.sh" "$NEW" "$W/build.sh" "${DOCKER_PLATFORM#linux/}" || die "the refreshed image is not as intended"

# Trivy reads the refreshed image from the registry by its digest, not from Docker: with the containerd image
# store a pull skips the layer blobs whose snapshot is already there, which it then cannot export (moby#49784,
# fixed in Docker 29.9.0; the ubuntu-26.04 runners have 29.4.2; distribution/ci/cve-check.sh). The staging
# package is private: Docker's login is lent read-only.
[[ "$NEW" =~ @sha256:[0-9a-f]{64}$ ]] || die "the refreshed image is not named by its digest: $NEW"
cfg="${DOCKER_CONFIG:-$HOME/.docker}/config.json"
[ -f "$cfg" ] || die "no Docker login ($cfg) for Trivy to read $NEW"
# the login must be in the file itself: a credential helper (credsStore, credHelpers) is not in Trivy's container
python3 -I - "$cfg" "${NEW%%/*}" <<'PY' || die "Docker's login for ${NEW%%/*} is not in $cfg (a credential helper?), so Trivy cannot read $NEW"
import json, sys
sys.exit(0 if json.load(open(sys.argv[1])).get("auths", {}).get(sys.argv[2], {}).get("auth") else 1)
PY
docker run --rm --user "$(id -u):$(id -g)" -e HOME=/tmp -v "$cfg:/tmp/.docker/config.json:ro" -v "$RD:/out" \
  "$TRIVY_IMAGE" image --quiet --image-src remote --platform "$DOCKER_PLATFORM" --scanners vuln --list-all-pkgs \
  --format json --output /out/trivy-report.json "$NEW" || die "Trivy scan failed"
docker run --rm --user "$(id -u):$(id -g)" -e HOME=/tmp -v "$RD:/out" "$TRIVY_IMAGE" convert --quiet \
  --format cyclonedx --output /out/sbom.cdx.json /out/trivy-report.json || die "no SBOM"
python3 -I - "$RD/trivy-report.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
os_fix, other = [], []
for r in d.get("Results", []):
    for v in r.get("Vulnerabilities") or []:
        if v["Severity"] in ("HIGH", "CRITICAL") and v.get("FixedVersion"):
            line = f'{v["Severity"]} {v["VulnerabilityID"]} {v["PkgName"]} {v["InstalledVersion"]} -> {v["FixedVersion"]} ({r["Target"]})'
            (os_fix if r.get("Class") == "os-pkgs" else other).append(line)
for line in other:
    print("reported (needs a rebuild):", line)
if os_fix:
    print("\n".join(os_fix), file=sys.stderr)
    sys.exit(f"{len(os_fix)} fixable HIGH/CRITICAL findings in OS packages after the refresh")
print("Trivy: no fixable HIGH/CRITICAL finding in OS packages")
PY
