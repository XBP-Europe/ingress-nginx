#!/usr/bin/env bash
# Build the ingress-nginx controller of this repository at an exact commit: the nginx base image from
# images/nginx/rootfs, the controller on top of it, and the DB-IP GeoIP database as one more layer;
# verify and scan them, and optionally push.
#
# Nothing is patched at build time: every change is a commit. The build stages `git archive <commit>`
# (tracked files only), so uncommitted changes are not built, and the image labels name the commit.
#
# Steps:
#   1. preflight   tools, disk space, registry credentials (with --push)
#   2. source      resolve --commit, stage it, read the versions (TAG, images/nginx/TAG, GOLANG_VERSION)
#                  and the Go build image pin (distribution/go-image)
#   3. sources     download every archive the base build fetches, check its sha256 against build.sh,
#                  PGP-verify the nginx tarball
#   4. base        build the nginx base image from the staged images/nginx/rootfs
#   5. controller  make build and make image with BASE_IMAGE = the base from step 4, then one layer with
#                  the DB-IP GeoIP database (geoip/fetch-dbip.sh) and the labels of the commit
#   6. verify      versions, ModSecurity module + CRS, every dynamic module loads (+ ldd), OpenTelemetry
#                  traces, GeoIP lookups, nginx -t on the snapshot (smoke/nginx-t-snapshot.sh)
#   7. scan        Trivy (report, SARIF for code scanning, CycloneDX SBOM) and govulncheck
#   8. push        with --push only; prints digests and Helm values, and writes build.json (commit,
#                  versions, the pushed digests, the Go image and GeoIP database) and a CycloneDX SBOM of
#                  the base next to the controller's (--report-dir), for the release's attestations
#
# Usage:
#   distribution/build-ingress-nginx.sh                         # build HEAD locally, no push
#   distribution/build-ingress-nginx.sh --commit release-v1.15  # another commit (any git revision)
#   distribution/build-ingress-nginx.sh --verify-only           # steps 1-3 only
#   distribution/build-ingress-nginx.sh --registry REG --revision release --push
#   distribution/build-ingress-nginx.sh --arch arm64            # arm64 images (needs QEMU, see --arch)
#
# Options (defaults in brackets):
#   --commit REV          the commit to build, any git revision of this repository           [HEAD]
#   --registry REG        image repository prefix; required with --push      [localhost/ingress-nginx]
#   --base-image REF      skip step 4 and use this base (e.g. an already pushed digest; same --arch)
#   --arch amd64|arm64    target architecture                                              [amd64]
#                         arm64: the Go binaries are cross-compiled (GOARCH, no cgo); the nginx base
#                         (C: nginx, ModSecurity, LuaJIT, OpenTelemetry) is compiled under QEMU, like
#                         upstream's multi-platform base build, and every image check runs emulated.
#                         Needs a binfmt handler for linux/arm64 on an amd64 host (not needed on an
#                         arm64 host): docker run --privileged --rm tonistiigi/binfmt --install arm64.
#                         Every tag gets the suffix -arm64 (base and controller); the controller
#                         reports the same version as the amd64 build. amd64 is unchanged.
#   --arch-suffix         also amd64 tags get their suffix (-amd64): the per-architecture images of a
#                         multi-arch release, which a later step combines into the index <tag>
#   --revision dev|release  what the controller reports and the tags say [dev]
#                         dev: <version>-dev.g<commit, 8 hex digits>, any build of a commit.
#                         release: <version>-xbp.g<commit>, the build of a release (release.yml stages
#                         it). The release number N is not part of the build: it is reserved after the
#                         gate and tagged on the gated digest (<version>-xbp.<N>). --push needs it given.
#   --push                push base and controller to --registry
#   --verify-only         stop after step 3
#   --min-free-gb N       required free space for Docker   [15]
#   --work-dir DIR        staging area (source, rootfs, Go caches)  [distribution/work/]
#                         the controller's build container runs as root: keep it outside a CI checkout
#   --report-dir DIR      Trivy report, SARIF + CycloneDX SBOM [<work-dir>/reports/]
#   --allow-findings      report fixable HIGH/CRITICAL findings instead of failing (trial builds)
#   --no-geoip            no GeoIP database layer (offline/trial builds only: a controller that runs
#                         with use-geoip2 needs the database)
#   --no-snapshot         skip nginx -t on the commit's smoke snapshot (trial builds only, e.g. the first
#                         image for a new snapshot); not with --push
#
# On a new Chainguard release: rebase this branch onto it, then `--verify-only` checks that every pinned
# source still matches; the full build and the test suites check the rest.
{  # parsed as a whole before it runs: bash reads a script while executing it, and editing a running
   # script made it execute shifted code

set -euo pipefail
# No default build attestations: with Docker's containerd image store (Docker 29, the ubuntu-26.04 runners) a build
# otherwise stores an index of the image and a provenance attestation, which docker save and docker push carry
# along; with the classic store (Docker 28) builds have none. Our provenance comes from the release workflow.
export BUILDX_NO_DEFAULT_ATTESTATIONS=1

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(git -C "$HERE" rev-parse --show-toplevel)"
REPO_URL=https://github.com/XBP-Europe/ingress-nginx
COMMIT_REV=HEAD
REGISTRY=localhost/ingress-nginx
REGISTRY_GIVEN=0
BASE_IMAGE_OVERRIDE=""
PUSH=0
VERIFY_ONLY=0
MIN_FREE_GB=15
ARCH=amd64
ARCH_SUFFIX_ALWAYS=0
REVISION=dev
REVISION_GIVEN=0
# The keys that sign the nginx release tarballs, pinned by fingerprint (nginx.org/en/pgp_keys.html links each
# key file): Sergey Kandaurov's signed 1.31.x up to 1.31.10, Roman Arutyunyan's 1.31.11. A signature counts when
# it is valid and made by one of these keys; a key nginx.org adds is not trusted until it is pinned here.
NGINX_PGP_KEYS=(
  "D6786CE303D9A9022998DC6CC8464D549AF75C0A pluknet"
  "43387825DDB1BB97EC36BA5D007C8D7C15D87369 arut"
)
WORK="$HERE/work"
REPORT_DIR=""
ALLOW_FINDINGS=0
GEOIP=1
SNAPSHOT_CHECK=1
# Vulnerability scanner and SBOM generator, pinned by digest. TRIVY_CACHE (env) keeps its database. From ghcr.io,
# Aqua's copy of the Docker Hub image (same digest) with its signature (registry/verify-trivy.sh).
TRIVY_IMAGE=ghcr.io/aquasecurity/trivy:0.77.0@sha256:6c905f47039ccead7e05e9c452b9a880e02d5a410d7eb6b70fa71fd9f7f54a36
# Call-graph check of the controller's Go code (golang.org/x/vuln, pinned module version).
# renovate: datasource=go depName=golang.org/x/vuln
GOVULNCHECK_VERSION=v1.11.0

while [ $# -gt 0 ]; do
  case "$1" in
    --commit) COMMIT_REV="$2"; shift 2 ;;
    --registry) REGISTRY="$2"; REGISTRY_GIVEN=1; shift 2 ;;
    --base-image) BASE_IMAGE_OVERRIDE="$2"; shift 2 ;;
    --arch) ARCH="$2"; shift 2 ;;
    --arch-suffix) ARCH_SUFFIX_ALWAYS=1; shift ;;
    --revision) REVISION="$2"; REVISION_GIVEN=1; shift 2 ;;
    --push) PUSH=1; shift ;;
    --verify-only) VERIFY_ONLY=1; shift ;;
    --min-free-gb) MIN_FREE_GB="$2"; shift 2 ;;
    --work-dir) WORK="$(realpath -m "$2")"; shift 2 ;;   # absolute: it is mounted into containers
    --report-dir) REPORT_DIR="$2"; shift 2 ;;
    --allow-findings) ALLOW_FINDINGS=1; shift ;;
    --no-geoip) GEOIP=0; shift ;;
    --no-snapshot) SNAPSHOT_CHECK=0; shift ;;
    -h|--help) sed -n '2,/^{  # parsed/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option: $1 (see --help)" >&2; exit 2 ;;
  esac
done

step() { printf '\n==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

case "$ARCH" in
  amd64) ARCH_SUFFIX="" ;;
  arm64) ARCH_SUFFIX="-arm64" ;;
  *) die "--arch must be amd64 or arm64, not '$ARCH'" ;;
esac
[ "$ARCH_SUFFIX_ALWAYS" = 0 ] || ARCH_SUFFIX="-$ARCH"
if [ "$PUSH" = 1 ]; then
  [ "$REGISTRY_GIVEN" = 1 ] || die "--push needs --registry"
  [ "$REVISION_GIVEN" = 1 ] || die "--push needs --revision (release or dev)"
  [ "$SNAPSHOT_CHECK" = 1 ] || die "--no-snapshot is for trial builds, not with --push"
fi
case "$REVISION" in
  dev|release) ;;
  *) die "--revision must be dev or release, not '$REVISION' (the release number is never a build input)" ;;
esac
BUILD_PLATFORM="linux/$ARCH"   # not named PLATFORM: the Makefile reads that variable
# Alpine as images/nginx/rootfs/Dockerfile pins it, a multi-platform index: runs as linux/$ARCH to prove
# emulation works.
PLATFORM_PROBE_IMAGE=alpine:3.25.1@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e

# Registry digest of a reference. From the "Digest:" line, not --format '{{.Manifest.Digest}}': older
# buildx ignores --format and prints the whole description.
# awk reads to the end: exiting early SIGPIPEs docker, which under pipefail aborts the build.
manifest_digest() { { docker buildx imagetools inspect "$1" 2>/dev/null || true; } | awk '$1=="Digest:" && d=="" {d=$2} END {print d}'; }
free_gb() { df -Pk "$1" | awk 'NR==2 {printf "%d", $4/1024/1024}'; }

# ---------------------------------------------------------------- 1. preflight
step "1/8 preflight"
for t in git docker make curl gpg sha256sum python3 tar; do
  command -v "$t" >/dev/null || die "missing tool: $t"
done
[ "$PUSH" = 0 ] || command -v crane >/dev/null || die "missing tool for --push: crane (distribution/registry/fetch-tools.sh)"
docker buildx version >/dev/null 2>&1 || die "docker buildx is required"
docker info >/dev/null 2>&1 || die "cannot talk to the Docker daemon"
# Another architecture than the host's runs through QEMU (binfmt_misc): the base build, the controller
# image's RUN step and every check in step 6 execute linux/$ARCH binaries.
# By the platform's own manifest digest, not the index digest: the classic image store keeps one platform
# per digest and will neither run a local arm64 copy as amd64 nor pull over it ("cannot overwrite digest").
# The index from Docker Hub's mirror first when DOCKER_HUB_MIRROR is set (ci/docker-hub-mirror.sh; imagetools
# does not pull through the Docker daemon and its mirror), else from Docker Hub; taken only when its bytes
# are the pinned digest.
probe_ref=""
for src in ${DOCKER_HUB_MIRROR:+"$DOCKER_HUB_MIRROR/library/$PLATFORM_PROBE_IMAGE"} "$PLATFORM_PROBE_IMAGE"; do
  probe_ref="$({ docker buildx imagetools inspect --raw "$src" 2>/dev/null || true; } | python3 -c '
import hashlib, json, sys
raw = sys.stdin.buffer.read()
if "sha256:" + hashlib.sha256(raw).hexdigest() != sys.argv[2]: sys.exit()
try: idx = json.loads(raw)
except ValueError: sys.exit()
for m in idx.get("manifests", []):
    p = m.get("platform", {})
    if p.get("os") == "linux" and p.get("architecture") == sys.argv[1] and p.get("variant", "v8") == "v8":
        print(m["digest"]); break' "$ARCH" "${PLATFORM_PROBE_IMAGE##*@}")"
  [ -z "$probe_ref" ] || break
done
[ -n "$probe_ref" ] || die "cannot resolve $PLATFORM_PROBE_IMAGE for $BUILD_PLATFORM (registry reachable?)"
probe_arch="$(docker run --rm --platform "$BUILD_PLATFORM" "${PLATFORM_PROBE_IMAGE%@*}@$probe_ref" uname -m 2>/dev/null || true)"
case "$ARCH:$probe_arch" in
  amd64:x86_64|arm64:aarch64) echo "linux/$ARCH containers run here ($probe_arch$([ "$(uname -m)" = "$probe_arch" ] || echo ', emulated'))" ;;
  *) die "cannot run $BUILD_PLATFORM containers (got '${probe_arch:-nothing}'); on an amd64 host register QEMU: docker run --privileged --rm tonistiigi/binfmt --install ${ARCH}" ;;
esac

DOCKER_ROOT="$(docker info --format '{{.DockerRootDir}}')"
if [ "$VERIFY_ONLY" = 0 ]; then
  have="$(free_gb "$DOCKER_ROOT")"
  [ "$have" -ge "$MIN_FREE_GB" ] ||
    die "only ${have} GB free under $DOCKER_ROOT; the nginx base build compiles nginx, ModSecurity, LuaJIT and OpenTelemetry from source and needs about ${MIN_FREE_GB} GB (estimate; override with --min-free-gb)"
  echo "free under $DOCKER_ROOT: ${have} GB"
fi

REG_HOST="${REGISTRY%%/*}"
case "$REG_HOST" in
  localhost|localhost:*|127.0.0.1|127.0.0.1:*) LOCAL_REGISTRY=1 ;;  # e.g. a test registry:2, no credentials
  *) LOCAL_REGISTRY=0 ;;
esac
if [ "$PUSH" = 1 ] && [ "$LOCAL_REGISTRY" = 0 ]; then
  python3 - "$REG_HOST" <<'PY' || die "no Docker credentials for $REG_HOST (docker login, or the registry's credential helper)"
import json, os, sys
host = sys.argv[1]
cfg = json.load(open(os.path.join(os.environ.get("DOCKER_CONFIG") or os.path.expanduser("~/.docker"), "config.json")))
ok = host in cfg.get("credHelpers", {}) or host in cfg.get("auths", {}) or bool(cfg.get("credsStore"))
sys.exit(0 if ok else 1)
PY
  echo "credentials configured for $REG_HOST"
fi

# ---------------------------------------------------------------- 2. source
COMMIT="$(git -C "$REPO" rev-parse -q --verify "$COMMIT_REV^{commit}")" || die "--commit $COMMIT_REV is no commit of $REPO"
SHORT="${COMMIT:0:8}"
step "2/8 source: commit $COMMIT ($COMMIT_REV)"
if [ "$COMMIT_REV" = HEAD ] && [ -n "$(git -C "$REPO" status --porcelain --untracked-files=no)" ]; then
  echo "note: the working tree has uncommitted changes; they are not built (the build stages commit $SHORT)"
fi
# The Makefile's build container runs as root and keeps its Go caches (.cache, .modcache) in the source
# tree: they stay between runs (of any commit), and cleaning goes through a container.
SRC="$WORK/src"
mkdir -p "$SRC"
if [ -n "$(ls -A "$SRC")" ]; then
  docker run --rm -v "$SRC:/src" "$PLATFORM_PROBE_IMAGE" \
    find /src -mindepth 1 -maxdepth 1 ! -name .cache ! -name .modcache -exec rm -rf {} +
fi
git -C "$REPO" archive "$COMMIT" | tar -x -C "$SRC"
CONTROLLER_VERSION="$(tr -d '[:space:]' < "$SRC/TAG")"    # e.g. v1.15.19
BASE_VERSION="$(tr -d '[:space:]' < "$SRC/images/nginx/TAG")"
[[ "$CONTROLLER_VERSION" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "TAG of $SHORT is '$CONTROLLER_VERSION', not vX.Y.Z"
# The upstream release this commit is based on: the nearest controller-v* tag, when the clone has the tags;
# this repository's own release tags controller-v<version>-xbp.<N> are not a base.
if based_on="$(git -C "$REPO" describe --tags --abbrev=0 --match 'controller-v*' --exclude 'controller-v*-xbp.*' \
    "$COMMIT" 2>/dev/null)"; then
  [ "$based_on" = "controller-$CONTROLLER_VERSION" ] ||
    die "TAG says $CONTROLLER_VERSION, but $SHORT is based on $based_on: update TAG with the rebase"
else
  echo "note: no upstream controller-v* tag in this clone; TAG ($CONTROLLER_VERSION) is not cross-checked"
fi
echo "controller $CONTROLLER_VERSION, nginx base $BASE_VERSION"

# Tags (README "Tags"): <version>-xbp.g<commit> for the build of a release, <version>-dev.g<commit>
# otherwise; what is inside (commit, nginx/ModSecurity/CRS/Go versions) goes into labels. The release
# number is not known here (release.yml reserves it after the gate, on this build's digest), so it is in
# no tag, label or binary of the build.
if [ "$REVISION" = dev ]; then REV_ID="dev.g$SHORT"; else REV_ID="xbp.g$SHORT"; fi
BASE_REF_LOCAL="$REGISTRY/nginx:${BASE_VERSION}-${REV_ID}${ARCH_SUFFIX}"
# The controller reports RELEASE_TAG on every architecture; only the image tags carry the suffix.
RELEASE_TAG="${CONTROLLER_VERSION}-${REV_ID}"
CONTROLLER_TAG="${RELEASE_TAG}${ARCH_SUFFIX}"
CONTROLLER_REF="$REGISTRY/controller:$CONTROLLER_TAG"
echo "base $BASE_REF_LOCAL, controller $CONTROLLER_REF"

# Go for the controller binaries (nginx-ingress-controller, dbg, wait-shutdown): GOLANG_VERSION, in the
# golang image the Makefile names, pinned by digest in distribution/go-image of the same commit.
GO_VER="$(tr -d '[:space:]' < "$SRC/GOLANG_VERSION")"
[[ "$GO_VER" =~ ^1\.[0-9]+\.[0-9]+$ ]] || die "GOLANG_VERSION of $SHORT must look like 1.26.11, not '$GO_VER'"
GO_IMAGE_SUFFIX="$(sed -n 's/.*E2E_IMAGE=golang:\$(GO_VERSION)-\([^ ]*\) .*/\1/p' "$SRC/Makefile" | head -1)"
[ -n "$GO_IMAGE_SUFFIX" ] || die "cannot find the golang build image in the Makefile"
GO_IMAGE="golang:${GO_VER}-${GO_IMAGE_SUFFIX}"
GO_PIN="$(tr -d '[:space:]' < "$SRC/distribution/go-image" 2>/dev/null || true)"
[[ "$GO_PIN" =~ ^golang:[^@]+@sha256:[0-9a-f]{64}$ ]] || die "distribution/go-image of $SHORT must be golang:<tag>@sha256:<64 hex>, not '$GO_PIN'"
[ "${GO_PIN%@*}" = "$GO_IMAGE" ] || die "distribution/go-image pins ${GO_PIN%@*}, but GOLANG_VERSION and the Makefile give $GO_IMAGE"
GO_DIGEST="${GO_PIN#*@}"
echo "Go $GO_VER in $GO_IMAGE@$GO_DIGEST"
# The Makefile runs the build in golang:<version>-<suffix> by tag, and `docker run` does not pull an image
# that exists locally: pulling the pinned digest and tagging it locally makes make and govulncheck use
# exactly that image.
docker pull -q "${GO_IMAGE%%:*}@$GO_DIGEST" >/dev/null || die "cannot pull ${GO_IMAGE%%:*}@$GO_DIGEST"
docker tag "${GO_IMAGE%%:*}@$GO_DIGEST" "$GO_IMAGE"
grep -qx "${GO_IMAGE%%:*}@$GO_DIGEST" < <(docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$GO_IMAGE") ||
  die "$GO_IMAGE is not $GO_DIGEST after tagging"

STAGE="$SRC/images/nginx/rootfs"
grep -q '^  echo "\$hash  \$f" | sha256sum -c -' "$STAGE/build.sh" || die "checksum verification is not active in build.sh"
! grep -qE '^get_src abc123' "$STAGE/build.sh" || die "placeholder hashes left in build.sh"

# ---------------------------------------------------------------- 3. sources
step "3/8 verify every source archive the base build downloads"
SRCDL="$WORK/sources"; rm -rf "$SRCDL"; mkdir -p "$SRCDL"
# Expand build.sh's own version variables so the URLs are exactly what the build requests.
bash -c '
  eval "$(grep -E "^export [A-Z0-9_]+=" "$1")"
  get_src(){ printf "%s %s\n" "$1" "$2"; }
  eval "$(awk "/^get_src /{c=\$0; while (c ~ /\\\\\$/) { getline n; sub(/\\\\\$/, \"\", c); c=c n } print c}" "$1")"
' _ "$STAGE/build.sh" > "$SRCDL/list.txt"
count=0; bad=0
while read -r hash url; do
  f="$SRCDL/$(basename "$url")"
  curl -fsSL --retry 3 --max-time 300 "$url" -o "$f" || die "download failed: $url"
  got="$(sha256sum "$f" | cut -d' ' -f1)"
  if [ "$got" != "$hash" ]; then echo "MISMATCH $url expected=$hash got=$got"; bad=$((bad + 1)); fi
  count=$((count + 1))
done < "$SRCDL/list.txt"
[ "$bad" = 0 ] || die "$bad of $count archives do not match the pinned hashes"
echo "$count archives match their pinned sha256"

NGINX_TGZ="$(awk '/nginx.org\/download\/nginx-/ {print $2}' "$SRCDL/list.txt")"
[ -n "$NGINX_TGZ" ] || die "could not find the nginx tarball URL"
GNUPGHOME="$(mktemp -d)"; export GNUPGHOME; trap 'rm -rf "$GNUPGHOME"' EXIT
for k in "${NGINX_PGP_KEYS[@]}"; do
  curl -fsSL "https://nginx.org/keys/${k#* }.key" | gpg --quiet --import 2>/dev/null || die "cannot import nginx.org/keys/${k#* }.key"
done
curl -fsSL "$NGINX_TGZ.asc" -o "$SRCDL/nginx.tar.gz.asc"
# VALIDSIG <signing key> ... <primary key>: either may be the pinned fingerprint (a subkey signs for its primary)
signer="$(gpg --status-fd 1 --verify "$SRCDL/nginx.tar.gz.asc" "$SRCDL/$(basename "$NGINX_TGZ")" 2>/dev/null |
  awk '$2 == "VALIDSIG" {print $3, $NF}' || true)"
pinned=""
for k in "${NGINX_PGP_KEYS[@]}"; do
  for f in $signer; do [ "$f" != "${k%% *}" ] || pinned="${k%% *} (${k#* })"; done
done
[ -n "$pinned" ] || die "PGP signature of $(basename "$NGINX_TGZ") is not a valid one by a pinned nginx key (signer: ${signer:-none})"
echo "$(basename "$NGINX_TGZ"): good PGP signature from $pinned"
upstream_digest="$(manifest_digest "$GO_IMAGE")"
[ "$upstream_digest" = "$GO_DIGEST" ] ||
  echo "WARNING: $GO_IMAGE now points to ${upstream_digest:-?} (pinned: $GO_DIGEST): the image was rebuilt upstream (e.g. Alpine fixes); update distribution/go-image after checking"
# Go stdlib CVEs are the usual scanner findings on the controller: say when a newer patch release is out.
go_minor="${GO_VER%.*}"
go_latest="$(curl -fsSL 'https://go.dev/dl/?mode=json&include=all' 2>/dev/null | python3 -c '
import json, sys
minor = sys.argv[1]
v = [r["version"][2:] for r in json.load(sys.stdin) if r["stable"] and r["version"].startswith("go" + minor + ".")]
print(max(v, key=lambda s: tuple(map(int, s.split(".")))) if v else "")' "$go_minor" 2>/dev/null || true)"
if [ -z "$go_latest" ]; then
  echo "note: could not look up the latest Go $go_minor release on go.dev"
elif [ "$go_latest" != "$GO_VER" ]; then
  echo "WARNING: Go $go_latest is out (building with $GO_VER): update GOLANG_VERSION and distribution/go-image"
else
  echo "Go $GO_VER is the latest $go_minor release"
fi

if [ "$VERIFY_ONLY" = 1 ]; then
  step "verify-only: done"
  exit 0
fi

# repo part of an image reference: strip "@digest" or a ":tag" in the last path element
# (a ":port" in the registry host is kept).
repo_of() {
  local ref="${1%%@*}" last="${1##*/}"
  case "$last" in *:*) ref="${ref%:*}" ;; esac
  printf '%s' "$ref"
}
# repo@sha256:… of a local image, for the repo it was pushed to (not just RepoDigests[0],
# which can belong to another repo when the image has several names). Empty if not pushed.
local_digest_ref() {
  local repo; repo="$(repo_of "$1")"
  grep -m1 "^${repo}@sha256:" < <(docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$1" 2>/dev/null) ||
    true
}
# push_image LOCAL_REF: pushes a local image and prints repo@sha256:…. crane uploads every layer itself from
# the saved image. Not docker push: it mounts layers that another repository of the same registry has (the
# base's layers from the base repository), and ghcr.io refuses such a mount into a package that does not
# exist yet ("unknown blob": the first release, 2026-12-08).
# docker save is safe here: the image was built in this run, so its layers are in Docker's store (moby#49784, a
# pull that skips the blob of a layer whose snapshot exists, concerns pulled images; Docker 29.4.2 on the runners)
push_image() {
  local t="$WORK/push-image.tar" d
  docker save "$1" -o "$t" || die "cannot save $1"
  d="$(crane push "$t" "$1")" || { rm -f "$t"; die "cannot push $1"; }
  rm -f "$t"
  [[ "$d" == "$(repo_of "$1")"@sha256:* ]] || die "crane pushed $1 but printed '$d'"
  printf '%s' "$d"
}
# repo@sha256:… for a reference: pushes a local image first when --push is set,
# otherwise resolves the digest from the registry.
resolve_to_digest() {
  local ref="$1" d
  case "$ref" in *@sha256:*) printf '%s' "$ref"; return ;; esac
  if docker image inspect "$ref" >/dev/null 2>&1; then
    if [ "$PUSH" = 1 ]; then push_image "$ref"; return; fi
    d="$(local_digest_ref "$ref")"
    [ -n "$d" ] && { printf '%s' "$d"; return; }
  fi
  d="$(manifest_digest "$ref")"; [ -n "$d" ] ||
    die "cannot resolve $ref to a digest: not a local image and not found in its registry"
  printf '%s@%s' "$(repo_of "$ref")" "$d"
}

# ---------------------------------------------------------------- 4. base
if [ -n "$BASE_IMAGE_OVERRIDE" ]; then
  step "4/8 base: using $BASE_IMAGE_OVERRIDE (not rebuilt)"
  BASE_IMAGE="$BASE_IMAGE_OVERRIDE"
  if [ "$PUSH" = 1 ]; then
    # The controller must be built on exactly the base that ends up in the registry.
    BASE_IMAGE="$(resolve_to_digest "$BASE_IMAGE_OVERRIDE")"
    echo "base pinned for the push: $BASE_IMAGE"
  fi
else
  step "4/8 build nginx base $BASE_REF_LOCAL (long: compiles from source)"
  # GitHub limits anonymous git access per IP: with GITHUB_TOKEN set or the GitHub CLI logged in, the token
  # goes in as the BuildKit secret github_token, which build.sh sends for github.com only. A secret is in
  # no layer and no cache key.
  secret=()
  if BUILD_GITHUB_TOKEN="${GITHUB_TOKEN:-$(command -v gh >/dev/null && gh auth token 2>/dev/null || true)}" && [ -n "$BUILD_GITHUB_TOKEN" ]; then
    export BUILD_GITHUB_TOKEN; secret=(--secret "id=github_token,env=BUILD_GITHUB_TOKEN")
    echo "GitHub clones authenticated (token from ${GITHUB_TOKEN:+GITHUB_TOKEN}${GITHUB_TOKEN:-gh auth token})"
  else
    echo "GitHub clones anonymous (no GITHUB_TOKEN, no gh login): GitHub may refuse them after many builds"
  fi
  docker buildx build --platform "$BUILD_PLATFORM" --load "${secret[@]}" \
    --label "org.opencontainers.image.source=$REPO_URL" \
    --label "org.opencontainers.image.revision=$COMMIT" \
    --label "org.opencontainers.image.version=$BASE_VERSION" \
    -t "$BASE_REF_LOCAL" "$STAGE"
  unset BUILD_GITHUB_TOKEN
  BASE_IMAGE="$BASE_REF_LOCAL"
  if [ "$PUSH" = 1 ]; then
    BASE_IMAGE="$(resolve_to_digest "$BASE_REF_LOCAL")"
    echo "pushed base: $BASE_IMAGE"
  fi
fi

# ---------------------------------------------------------------- 5. controller
step "5/8 build controller $CONTROLLER_REF on $BASE_IMAGE"
# Two calls: the Go build runs natively in the Go image and cross-compiles for ARCH (GOARCH, CGO off);
# only the image build is linux/ARCH. make exports command-line variables to its recipes, so PLATFORM
# in one call would also make run-in-docker.sh start the Go container emulated. HOME is an empty directory:
# run-in-docker.sh mounts $HOME/.kube into the container, and the build needs no kubeconfig (DOCKER_CONFIG
# keeps the Docker CLI's own configuration).
mkdir -p "$WORK/empty-home/.kube"
docker_config="${DOCKER_CONFIG:-$HOME/.docker}"
DOCKER_CONFIG="$docker_config" HOME="$WORK/empty-home" make -C "$SRC" build \
  ARCH="$ARCH" \
  TAG="$RELEASE_TAG" \
  GO_VERSION="$GO_VER" \
  COMMIT_SHA="$SHORT" \
  REPO_INFO="$REPO_URL"
platform_args=()
[ "$ARCH" = amd64 ] || platform_args=(PLATFORM_FLAG=--platform PLATFORM="$BUILD_PLATFORM")
make -C "$SRC" image \
  ARCH="$ARCH" \
  TAG="$CONTROLLER_TAG" \
  REGISTRY="$REGISTRY" \
  BASE_IMAGE="$BASE_IMAGE" \
  COMMIT_SHA="$SHORT" \
  "${platform_args[@]}"

# One more layer: the GeoIP database (DB-IP Country Lite, monthly; a controller with use-geoip2 needs it)
# and the labels of this build. The upstream Dockerfile's labels name kubernetes/ingress-nginx and a short
# commit; these name this repository and the full commit. The database is data, not source: its labels
# name its release, and an OS/GeoIP refresh replaces it.
LAYER_CTX="$WORK/layer-$CONTROLLER_TAG"; rm -rf "$LAYER_CTX"; mkdir -p "$LAYER_CTX"
ctrl_user="$(docker image inspect --format '{{.Config.User}}' "$CONTROLLER_REF")"
{
  echo "FROM $CONTROLLER_REF"
  if [ "$GEOIP" = 1 ]; then
    "$HERE/geoip/fetch-dbip.sh" "$LAYER_CTX" >&2 || die "GeoIP database download failed (offline? --no-geoip for a trial build)"
    # shellcheck disable=SC1091
    . "$LAYER_CTX/dbip.env"
    echo "USER 0"
    echo "COPY GeoLite2-Country.mmdb DBIP-LICENSE.txt /etc/ingress-controller/geoip/"
    echo "USER ${ctrl_user:-0}"
    echo "LABEL eu.xbp-europe.geoip.source=\"DB-IP IP to Country Lite (CC BY 4.0)\" eu.xbp-europe.geoip.release=\"$DBIP_RELEASE\" eu.xbp-europe.geoip.sha256=\"$DBIP_SHA256\""
  fi
  echo "LABEL org.opencontainers.image.source=\"$REPO_URL\" org.opencontainers.image.revision=\"$COMMIT\" org.opencontainers.image.version=\"$RELEASE_TAG\" org.opencontainers.image.title=\"ingress-nginx controller (XBP Europe distribution)\" org.opencontainers.image.vendor=\"XBP Europe\""
} > "$LAYER_CTX/Dockerfile"
docker build -q --platform "$BUILD_PLATFORM" -t "$CONTROLLER_REF" -f "$LAYER_CTX/Dockerfile" "$LAYER_CTX" >/dev/null ||
  die "build of the GeoIP and label layer failed"
if [ "$GEOIP" = 1 ]; then
  echo "GeoIP database layer: DB-IP $DBIP_RELEASE (sha256 ${DBIP_SHA256:0:12})"
else
  echo "no GeoIP database layer (--no-geoip): this image must not run with use-geoip2"
fi

# ---------------------------------------------------------------- 6. verify
step "6/8 verify the controller image"
run() { docker run --rm --platform "$BUILD_PLATFORM" --entrypoint sh "$CONTROLLER_REF" -c "$1"; }
img_arch="$(docker image inspect --format '{{.Os}}/{{.Architecture}}' "$CONTROLLER_REF")"
[ "$img_arch" = "$BUILD_PLATFORM" ] || die "$CONTROLLER_REF is $img_arch, expected $BUILD_PLATFORM"
[ "$(docker image inspect --format '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$CONTROLLER_REF")" = "$COMMIT" ] ||
  die "$CONTROLLER_REF does not carry the label revision=$COMMIT"
ver="$(docker run --rm --platform "$BUILD_PLATFORM" --entrypoint /nginx-ingress-controller "$CONTROLLER_REF" --version 2>&1 || true)"
grep -q "Release: *$RELEASE_TAG" <<<"$ver" || { echo "$ver" >&2; die "controller does not report release $RELEASE_TAG"; }
grep -q "Build: *$SHORT" <<<"$ver" || { echo "$ver" >&2; die "controller does not report build $SHORT"; }
echo "controller reports $RELEASE_TAG, build $SHORT ($img_arch)"
nv="$(run 'nginx -v 2>&1')"; echo "$nv"
run 'test -f /etc/nginx/modules/ngx_http_modsecurity_module.so' || die "ModSecurity module missing"
run 'test -d /etc/nginx/owasp-modsecurity-crs/rules' || die "OWASP CRS rules missing"
echo "ModSecurity module and OWASP CRS present"
export DOCKER_PLATFORM="$BUILD_PLATFORM"   # read by check-lookup.sh and nginx-t-snapshot.sh
if [ "$GEOIP" = 1 ]; then "$HERE/geoip/check-lookup.sh" "$CONTROLLER_REF" || die "GeoIP2 check failed"; fi
# The configuration the smoke test's inputs render (smoke/snapshots/nginx.conf of the commit) must pass
# nginx -t in this image — nginx, modules, Lua files, ModSecurity/CRS and the GeoIP database together,
# without a cluster.
SNAPSHOT="$SRC/distribution/smoke/snapshots/nginx.conf"
if [ "$SNAPSHOT_CHECK" = 0 ]; then
  echo "snapshot nginx -t skipped (--no-snapshot)"
elif [ "$GEOIP" = 0 ]; then
  echo "snapshot nginx -t skipped (--no-geoip: the snapshot needs the GeoIP database)"
else
  [ -s "$SNAPSHOT" ] || die "no distribution/smoke/snapshots/nginx.conf in $SHORT (--no-snapshot for a trial build)"
  "$HERE/smoke/nginx-t-snapshot.sh" "$CONTROLLER_REF" "$SNAPSHOT" || die "nginx -t rejects the snapshot"
fi
# The CRS must load through this libmodsecurity (what enable-owasp-modsecurity-crs does at runtime), and
# every rule file must be included: a fixed include list silently dropped files (RUBY, 999-AFTER).
crs_out="$(run 'printf "load_module /etc/nginx/modules/ngx_http_modsecurity_module.so;\npid /tmp/ms.pid;\nerror_log /dev/stderr notice;\nevents {}\nhttp { modsecurity on; modsecurity_rules_file /etc/nginx/modsecurity/modsecurity.conf; modsecurity_rules_file /etc/nginx/owasp-modsecurity-crs/nginx-modsecurity.conf; server { listen 8080; } }\n" > /tmp/ms.conf && nginx -t -p /tmp -e /dev/stderr -c /tmp/ms.conf 2>&1')" ||
  { echo "$crs_out" >&2; die "nginx -t fails with ModSecurity + OWASP CRS loaded"; }
crs_rules="$(echo "$crs_out" | sed -n 's#.*rules loaded inline/local/remote: [0-9]*/\([0-9]*\)/.*#\1#p' | head -1)"
[ "${crs_rules:-0}" -gt 0 ] || { echo "$crs_out" >&2; die "ModSecurity loaded no CRS rules"; }
crs_ver="$(run 'sed -n "s/^.*setvar:tx.crs_setup_version=\([0-9]*\).*/\1/p" /etc/nginx/owasp-modsecurity-crs/crs-setup.conf | head -1')"
crs_missing="$(run 'cd /etc/nginx/owasp-modsecurity-crs && grep -q "rules/\*\.conf" nginx-modsecurity.conf && exit 0; for f in rules/*.conf; do grep -q "$f" nginx-modsecurity.conf || echo "$f"; done' || true)"
echo "OWASP CRS loads through libmodsecurity: $crs_rules rules (crs_setup_version ${crs_ver:-?})"
[ -z "$crs_missing" ] || echo "WARNING: CRS rule files not included by nginx-modsecurity.conf: $(echo $crs_missing)"
want_msc="$(sed -n 's/^export MODSECURITY_LIB_VERSION=//p' "$STAGE/build.sh")"
# the version the module reports while loading the CRS above ("libmodsecurity3 version X.Y.Z", the ModSecurity of
# this build, whose checkout build.sh pins by commit); the library's own "ModSecurity vX.Y.Z" is no longer one string
# in the binary since v3.0.18 (the compiler stores the text in parts, a bare "ModSecurity v3.0" among them)
have_msc="$(sed -n 's/.*libmodsecurity3 version \([0-9][0-9.]*[0-9]\).*/v\1/p' <<<"$crs_out" | head -1)"
[ "$have_msc" = "$want_msc" ] || die "libmodsecurity is ${have_msc:-unknown}, build.sh pins $want_msc"
echo "libmodsecurity $have_msc (as pinned)"
# the CRS release in the image (each rule file's header "# OWASP CRS ver.X.Y.Z"), as build.sh pins it
want_crs="$(sed -n 's/^export OWASP_MODSECURITY_CRS_VERSION=//p' "$STAGE/build.sh")"
have_crs="$(run 'sed -n "s/^# OWASP CRS ver\.\([0-9][0-9.]*[0-9]\)$/v\1/p" /etc/nginx/owasp-modsecurity-crs/rules/REQUEST-901-INITIALIZATION.conf | head -1')"
[ -n "$want_crs" ] || die "build.sh pins no OWASP CRS version"
[ "$have_crs" = "$want_crs" ] || die "OWASP CRS is ${have_crs:-unknown}, build.sh pins $want_crs"
echo "OWASP CRS $have_crs (as pinned)"
# ModSecurity and nginx must use the same regex library: ModSecurity v3.0.16 flipped its default
# from legacy PCRE to PCRE2, and nginx picks PCRE2 automatically when its headers are present.
pcre_msc="$(run 'ldd /usr/local/modsecurity/lib/libmodsecurity.so.3' | grep -oE 'libpcre[^ ]*' | sort -u | tr '\n' ' ')"
pcre_ngx="$(run 'ldd /usr/bin/nginx' | grep -oE 'libpcre[^ ]*' | sort -u | tr '\n' ' ')"
[ -n "$pcre_msc" ] && [ "$pcre_msc" = "$pcre_ngx" ] && [ "$(echo $pcre_msc | wc -w)" = 1 ] ||
  die "regex library mismatch: libmodsecurity links '${pcre_msc}', nginx links '${pcre_ngx}'"
echo "ModSecurity and nginx both use ${pcre_msc% }"
# Every dynamic module must load into this nginx: the template loads most of them only when a setting or an
# annotation asks (auth-type digest, enable-brotli, OpenTelemetry, stream GeoIP2), so a broken one would first
# show as a refused reload for every host. The checks above load only ModSecurity and GeoIP2. Plus ldd of nginx,
# the modules and the Lua/ModSecurity C libraries for a missing shared library (musl: "Error loading shared
# library"; the modules' "symbol not found" for nginx's own symbols is expected). After SUSE's validate-modules.
mod_out="$(run 'cd /etc/nginx/modules && { for m in *.so; do echo "load_module /etc/nginx/modules/$m;"; done; printf "pid /tmp/mod.pid;\nerror_log /dev/stderr notice;\nevents {}\n"; } > /tmp/mod.conf && nginx -t -p /tmp -e /dev/stderr -c /tmp/mod.conf 2>&1 && echo "modules=$(ls *.so | wc -l)"')" ||
  { echo "$mod_out" >&2; die "nginx -t fails with every module in /etc/nginx/modules loaded"; }
lib_missing="$(run 'for f in /usr/bin/nginx /etc/nginx/modules/*.so $(find /usr/local/lib /usr/local/modsecurity/lib -name "*.so*" -type f 2>/dev/null); do ldd "$f" 2>&1 | grep -E "Error loading shared library|=> not found" | sed "s#^#$f: #"; done' || true)"
[ -z "$lib_missing" ] || { echo "$lib_missing" >&2; die "missing shared libraries (ldd)"; }
echo "all ${mod_out##*modules=} dynamic modules load into nginx; ldd finds no missing library"
# The brotli filter must use Alpine's libbrotlienc, which an OS refresh updates and Trivy reports, not an encoder
# built from ngx_brotli's brotli submodule, which gives headers only here (distribution/release/exposure says so).
brotli_lib="$(run 'ldd /etc/nginx/modules/ngx_http_brotli_filter_module.so 2>/dev/null | grep -oE "=> /usr/lib/libbrotlienc[^ ]*" && apk info -W /usr/lib/libbrotlienc.so.1 2>/dev/null' || true)"
grep -q 'owned by brotli-libs-' <<<"$brotli_lib" || die "ngx_http_brotli_filter_module.so does not link Alpine's libbrotlienc: ${brotli_lib:-nothing}"
echo "the brotli module links Alpine's ${brotli_lib##*owned by }"
# OpenTelemetry must trace, not only load: opentelemetry-cpp-contrib's nginx.cmake would compile otel_ngx_module
# against the headers of a stock nginx download, not this patched tree, so a patch that changes a struct the
# module reads would leave it loading but declining every request: no span, an empty $opentelemetry_trace_id, no
# traceparent upstream (chainguard-forks/ingress-nginx #76). images/nginx/rootfs/build.sh compiles it against the
# patched tree instead; this check proves the result. A request through a location with
# `opentelemetry on` must reach its upstream with the trace ID nginx reports, and an incoming traceparent must
# keep its trace ID. No collector runs; failed exports stay in the background.
read -r -d '' otel_sh <<'EOF' || true
d=/tmp/otel; mkdir -p "$d"
printf '%s\n' 'exporter = "otlp"' 'processor = "batch"' '[exporters.otlp]' 'host = "127.0.0.1"' 'port = 4317' \
  '[processors.batch]' 'max_queue_size = 2048' 'schedule_delay_millis = 5000' 'max_export_batch_size = 512' \
  '[service]' 'name = "build-check"' '[sampler]' 'name = "AlwaysOn"' 'ratio = 1.0' 'parent_based = false' > "$d/otel.toml"
cat > "$d/nginx.conf" <<'CONF'
load_module /etc/nginx/modules/otel_ngx_module.so;
pid /tmp/otel/nginx.pid;
error_log /dev/stderr notice;
events {}
http {
    opentelemetry_config /tmp/otel/otel.toml;
    access_log off;
    client_body_temp_path /tmp/otel/body;
    proxy_temp_path /tmp/otel/proxy;
    fastcgi_temp_path /tmp/otel/fastcgi;
    server {
        listen 127.0.0.1:18080;
        location / {
            opentelemetry on;
            opentelemetry_propagate;
            add_header X-Trace-Id "$opentelemetry_trace_id" always;
            proxy_pass http://127.0.0.1:18081;
        }
    }
    server {
        listen 127.0.0.1:18081;
        location / { return 200 "$http_traceparent"; }
    }
}
CONF
nginx -p "$d" -e /dev/stderr -c "$d/nginx.conf" || exit 1
i=0; until curl -fso /dev/null http://127.0.0.1:18080/; do i=$((i+1)); [ "$i" -lt 100 ] || exit 1; sleep 0.1; done
curl -fs -D "$d/h1" -o "$d/b1" http://127.0.0.1:18080/ &&
  curl -fs -D "$d/h2" -o "$d/b2" -H 'traceparent: 00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01' http://127.0.0.1:18080/ || exit 1
echo "trace1=$(tr -d '\r' < "$d/h1" | sed -n 's/^X-Trace-Id: *//p')"; echo "upstream1=$(cat "$d/b1")"
echo "trace2=$(tr -d '\r' < "$d/h2" | sed -n 's/^X-Trace-Id: *//p')"; echo "upstream2=$(cat "$d/b2")"
EOF
otel_out="$(run "$otel_sh" 2>&1)" || { echo "$otel_out" >&2; die "nginx with otel_ngx_module did not start or answer"; }
otel_tid="$(echo "$otel_out" | sed -n 's/^trace1=//p')"; otel_up="$(echo "$otel_out" | sed -n 's/^upstream1=//p')"
otel_tid2="$(echo "$otel_out" | sed -n 's/^trace2=//p')"; otel_up2="$(echo "$otel_out" | sed -n 's/^upstream2=//p')"
otel_in=0af7651916cd43dd8448eb211c80319c
[[ "$otel_tid" =~ ^[0-9a-f]{32}$ ]] && [ "$otel_tid" != 00000000000000000000000000000000 ] &&
  [[ "$otel_up" =~ ^00-${otel_tid}-[0-9a-f]{16}-01$ ]] &&
  [ "$otel_tid2" = "$otel_in" ] && [[ "$otel_up2" =~ ^00-${otel_in}-[0-9a-f]{16}-01$ ]] ||
  { echo "$otel_out" >&2; die "otel_ngx_module loads but does not trace (trace ID '$otel_tid', upstream traceparent '$otel_up'); see chainguard-forks/ingress-nginx #76"; }
echo "OpenTelemetry traces: trace ID $otel_tid reaches the upstream in traceparent; an incoming trace ID is kept"
want_ngx="$(sed -n 's/^export NGINX_VERSION=//p' "$STAGE/build.sh")"
have_ngx="$(run 'nginx -v 2>&1' | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)"
[ "$have_ngx" = "$want_ngx" ] || die "nginx is ${have_ngx:-unknown}, build.sh pins $want_ngx"
# Exactly "nginx/<version>": OpenResty patches this build does not use would show up here, e.g.
# server_header ("openresty/...") or no_pool ("(no pool)", memory pools disabled).
ngx_v="$(run 'nginx -v 2>&1')"
[ "$ngx_v" = "nginx version: nginx/$want_ngx" ] || die "unexpected nginx build: '$ngx_v' (expected 'nginx version: nginx/$want_ngx')"
echo "nginx $have_ngx (as pinned)"
# The image as intended: configure flags and modules exactly as build.sh, hardening, OpenSSL 3, user www-data
# (UID 101), capabilities on exactly the three binaries, no setuid/setgid or world-writable file
"$HERE/image-manifest.sh" "$CONTROLLER_REF" "$STAGE/build.sh" "$ARCH" || die "the controller image is not as intended"
# The drop-alias-root patch removes the root/alias directives (snippets cannot read files).
ra_out="$(run 'printf "pid /tmp/ra.pid;\nerror_log /dev/stderr;\nevents {}\nhttp { server { listen 8080; root /tmp; } }\n" > /tmp/ra.conf; nginx -t -p /tmp -e /dev/stderr -c /tmp/ra.conf 2>&1' || true)"
grep -q 'unknown directive "root"' <<<"$ra_out" || { echo "$ra_out" >&2; die "nginx still accepts the root directive: drop-alias-root is missing"; }
echo "root/alias directives removed (drop-alias-root present)"
# The runtime image does not install GNU patch (images/nginx/rootfs/Dockerfile); it must not be in the image.
# Not for --base-image: that base was not built from this commit.
if [ -n "$BASE_IMAGE_OVERRIDE" ]; then
  echo "GNU patch: not checked (--base-image; the base was not built from this commit)"
else
  has_patch="$(run 'if apk info -e patch >/dev/null 2>&1 || [ -e /usr/bin/patch ]; then echo yes; else echo no; fi')"
  [ "$has_patch" = no ] || die "GNU patch is in the image (${has_patch:-check failed})"
  echo "GNU patch not in the image"
fi
[ "$(run 'id -un')" = www-data ] || die "image does not run as www-data"
# The Go binaries are for the target architecture (the base's own binaries are checked by running them).
for b in /nginx-ingress-controller /dbg /wait-shutdown; do
  elf="$(run "od -An -tx1 -j18 -N2 $b" | tr -d ' ')"
  case "$ARCH:$elf" in amd64:3e00|arm64:b700) ;; *) die "$b is not an $ARCH binary (ELF e_machine $elf)" ;; esac
done
# Each Go binary embeds exactly one "go1.x.y": the toolchain it was compiled with.
for b in /nginx-ingress-controller /dbg /wait-shutdown; do
  have_go="$(run "grep -aoE 'go1\.[0-9]+\.[0-9]+' $b | sort -u | tr '\n' ' '")"
  [ "$have_go" = "go$GO_VER " ] || die "$b was compiled with '${have_go% }', expected go$GO_VER"
done
echo "Go binaries compiled with go$GO_VER"

# ---------------------------------------------------------------- 7. scan
# One Trivy scan of the controller image (it contains the base, so this covers the OS packages too),
# before anything of the controller is pushed. The JSON report lists all packages, so the CycloneDX
# SBOM is converted from it rather than from a second scan. Fixable HIGH/CRITICAL findings fail the
# build unless --allow-findings; unfixed ones are reported only (nothing to update to), and so are OS
# packages whose fix Alpine has not published for this architecture yet (see below).
step "7/8 scan the controller image (Trivy)"
REPORT_DIR="${REPORT_DIR:-$WORK/reports}"
RD="$REPORT_DIR/$CONTROLLER_TAG"
TRIVY_CACHE="${TRIVY_CACHE:-$WORK/trivy-cache}"
mkdir -p "$RD" "$TRIVY_CACHE"
RD="$(cd "$RD" && pwd)"; TRIVY_CACHE="$(cd "$TRIVY_CACHE" && pwd)"
"$HERE/registry/verify-trivy.sh" "$TRIVY_IMAGE" || die "the Trivy image does not verify"   # signed by Aqua's release workflow
trivy() {  # as the calling user, so reports and cache stay deletable; docker group for the socket
  docker run --rm --user "$(id -u):$(id -g)" --group-add "$(stat -c %g /var/run/docker.sock)" -e HOME=/tmp \
    -v /var/run/docker.sock:/var/run/docker.sock -v "$TRIVY_CACHE:/cache" -v "$RD:/out" \
    "$TRIVY_IMAGE" --cache-dir /cache "$@"
}
trivy image --quiet --scanners vuln --list-all-pkgs --format json --output /out/trivy-report.json "$CONTROLLER_REF" ||
  die "Trivy scan of $CONTROLLER_REF failed"
trivy convert --quiet --format cyclonedx --output /out/sbom.cdx.json /out/trivy-report.json ||
  die "Trivy could not convert the report into a CycloneDX SBOM"
# every finding, below the gate too, for GitHub code scanning (build-verify.yml uploads it on main)
trivy convert --quiet --format sarif --output /out/trivy-results.sarif /out/trivy-report.json ||
  die "Trivy could not convert the report into SARIF"
fixable="$(python3 - "$RD/trivy-report.json" <<'PY'
import collections, json, sys
d = json.load(open(sys.argv[1]))
sev = collections.Counter(); pkgs = 0; fix = []
for r in d.get("Results", []):
    pkgs += len(r.get("Packages") or [])
    for v in r.get("Vulnerabilities") or []:
        sev[v["Severity"]] += 1
        if v["Severity"] in ("HIGH", "CRITICAL") and v.get("FixedVersion"):
            # class, package, installed version, the finding
            fix.append("\t".join([r.get("Class", ""), v["PkgName"], v["InstalledVersion"],
                f'{v["Severity"]} {v["VulnerabilityID"]} {v["PkgName"]} {v["InstalledVersion"]} -> {v["FixedVersion"]} ({r["Target"]})']))
counts = ", ".join(f"{k} {sev[k]}" for k in ("CRITICAL", "HIGH", "MEDIUM", "LOW", "UNKNOWN") if sev[k]) or "none"
print(f"Trivy: {pkgs} packages, findings: {counts}", file=sys.stderr)
print("\n".join(fix))
PY
)"
echo "report: $RD/trivy-report.json, SARIF: $RD/trivy-results.sarif, SBOM: $RD/sbom.cdx.json"
if [ "$PUSH" = 1 ]; then  # the base is published too, with its own SBOM; its packages are in the scan above
  trivy image --quiet --scanners vuln --list-all-pkgs --format json --output /out/trivy-report-base.json "$BASE_IMAGE" &&
    trivy convert --quiet --format cyclonedx --output /out/sbom-base.cdx.json /out/trivy-report-base.json ||
    die "Trivy could not make the SBOM of the base $BASE_IMAGE"
  echo "SBOM of the base: $RD/sbom-base.cdx.json"
fi
# An OS package whose fix Alpine has not yet published for this architecture cannot be fixed by a build: the
# image's RUN steps `apk upgrade` to the newest version there is (2026-12: aarch64 kept busybox 1.38.0-r9 for
# days while x86_64 had the fix). Such a finding waits for Alpine: reported, and in the report, not failed. It
# does fail when Alpine's index, read now from the image's own repositories, has any other version of the
# package than the image's (the build missed it), lacks the package, or cannot be read; and every other finding
# (Go binaries) fails as before. The refresh picks the fix up once every architecture has it.
# The exception expires: past this date, a finding that still waits fails the build again, until a reviewed commit
# moves the date (2026-12-19: Alpine's ARM build hosts frozen since 2026-12-15, no ETA; check-updates.sh warns
# while aarch64 lags). A dated exception, as other projects' hard gates handle per-architecture lag.
ALPINE_WAIT_UNTIL=2027-01-15
blocking=""; waiting=""
if [ -n "$fixable" ]; then
  printf '%s\n' "$fixable" > "$RD/fixable.tsv"
  if grep -q '^os-pkgs' "$RD/fixable.tsv"; then
    repos="$(run 'cat /etc/apk/repositories')" || die "cannot read the image's /etc/apk/repositories"
  else repos=""; fi
  classified="$(python3 -I - "$ARCH" "$RD/fixable.tsv" "$repos" <<'PY'
import io, sys, tarfile, urllib.request
arch = {"amd64": "x86_64", "arm64": "aarch64"}[sys.argv[1]]
rows = [l.split("\t", 3) for l in open(sys.argv[2]).read().splitlines() if l]
repos = [l.strip() for l in sys.argv[3].splitlines() if l.strip().startswith("https://")]
avail, err = {}, None
if any(r[0] == "os-pkgs" for r in rows):
    try:
        if not repos:
            raise ValueError("no https repository in /etc/apk/repositories")
        for repo in repos:
            url = f"{repo.rstrip('/')}/{arch}/APKINDEX.tar.gz"
            with urllib.request.urlopen(url, timeout=60) as f:
                data = f.read()
            with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as t:
                text = t.extractfile("APKINDEX").read().decode()
            for rec in text.split("\n\n"):
                kv = dict(l.split(":", 1) for l in rec.splitlines() if len(l) > 1 and l[1] == ":")
                if "P" in kv and "V" in kv:
                    avail.setdefault(kv["P"], set()).add(kv["V"])
    except Exception as e:
        err = f"{type(e).__name__}: {e}"
for cls, pkg, installed, line in rows:
    if cls == "os-pkgs" and err is None and avail.get(pkg) == {installed}:
        print(f"WAIT\t{line}: Alpine's {arch} index has {pkg} {installed} only")
    elif cls == "os-pkgs":
        have = ", ".join(sorted(avail.get(pkg, []))) or "none"
        print(f"FAIL\t{line}: Alpine's {arch} index: {err or 'has ' + have}")
    else:
        print(f"FAIL\t{line}")
PY
)" || die "cannot classify the fixable findings"
  blocking="$(sed -n 's/^FAIL\t//p' <<<"$classified")"; waiting="$(sed -n 's/^WAIT\t//p' <<<"$classified")"
  if [ -n "$waiting" ] && [ "$(date -u +%F)" \> "$ALPINE_WAIT_UNTIL" ]; then
    blocking="$(printf '%s\n%s' "$blocking" "$(awk -v d="$ALPINE_WAIT_UNTIL" '{print $0 " (waiting for Alpine expired on " d ")"}' <<<"$waiting")" | sed '/^$/d')"
    waiting=""
  fi
  rm -f "$RD/fixable.tsv"
fi
if [ -n "$waiting" ]; then
  echo "$(echo "$waiting" | wc -l) fixable HIGH/CRITICAL findings wait for Alpine (not published for $ARCH yet; reported, not failed):"
  echo "$waiting" | sed 's/^/  /'
fi
if [ -n "$blocking" ]; then
  echo "$blocking" | sed 's/^/  /'
  if [ "$ALLOW_FINDINGS" = 1 ]; then
    echo "WARNING: $(echo "$blocking" | wc -l) fixable HIGH/CRITICAL findings in $CONTROLLER_TAG (--allow-findings)"
  else
    die "$(echo "$blocking" | wc -l) fixable HIGH/CRITICAL findings in $CONTROLLER_REF (fix them, or --allow-findings for a trial)"
  fi
elif [ -z "$waiting" ]; then
  echo "no fixable HIGH/CRITICAL findings"
fi

# govulncheck: which Go vulnerabilities the controller binaries can actually reach (call graph), with
# the same source and the same Go as the build. Trivy reports what is present; this says what is called.
# Reachable findings fail the build unless --allow-findings.
step "7/8 govulncheck the controller's Go code ($GOVULNCHECK_VERSION, Go $GO_VER)"
docker run --rm -v "$SRC:/src" -w /src -e GOCACHE=/src/.cache -e GOMODCACHE=/src/.modcache \
  -e GOTOOLCHAIN=local -e GOFLAGS=-buildvcs=false "$GO_IMAGE" sh -c \
  "GOBIN=/tmp/bin go install golang.org/x/vuln/cmd/govulncheck@$GOVULNCHECK_VERSION >/dev/null 2>&1 &&
   GOARCH=$ARCH /tmp/bin/govulncheck -format json ./cmd/nginx ./cmd/dbg ./cmd/waitshutdown" > "$RD/govulncheck.json" ||
  die "govulncheck failed (see $RD/govulncheck.json)"
reachable="$(python3 - "$RD/govulncheck.json" <<'PY'
import json, sys
dec = json.JSONDecoder(); s = open(sys.argv[1]).read(); i = 0; osv = {}; called = {}; present = set()
while i < len(s):
    while i < len(s) and s[i].isspace(): i += 1
    if i >= len(s): break
    m, i = dec.raw_decode(s, i)
    if "osv" in m: osv[m["osv"]["id"]] = m["osv"]
    f = m.get("finding")
    if f:
        present.add(f["osv"])
        fr = (f.get("trace") or [{}])[0]
        if fr.get("function"):  # symbol level: the vulnerable function is on a call path
            called.setdefault(f["osv"], f"{fr.get('module')}@{fr.get('version')} {fr.get('package','')}.{fr['function']} (fixed: {f.get('fixed_version') or 'none'})")
print(f"govulncheck: {len(present)} vulnerabilities in required modules, {len(called)} reachable", file=sys.stderr)
for k, v in sorted(called.items()):
    print(f"{k} {osv.get(k, {}).get('aliases', [''])[0] if osv.get(k, {}).get('aliases') else ''} {v}")
PY
)"
echo "report: $RD/govulncheck.json"
if [ -n "$reachable" ]; then
  echo "$reachable" | sed 's/^/  /'
  if [ "$ALLOW_FINDINGS" = 1 ]; then
    echo "WARNING: $(echo "$reachable" | wc -l) reachable Go vulnerabilities in $CONTROLLER_TAG (--allow-findings)"
  else
    die "$(echo "$reachable" | wc -l) reachable Go vulnerabilities (bump the module or GOLANG_VERSION, or --allow-findings for a trial)"
  fi
else
  echo "no reachable Go vulnerabilities"
fi

# ---------------------------------------------------------------- 8. push
if [ "$PUSH" = 1 ]; then
  step "8/8 push controller"
  DIGEST="$(push_image "$CONTROLLER_REF")"
  echo "pushed controller: $DIGEST"
  # The build record the release stages and attests (distribution/release/provenance.py): what was built
  # from what, by digest.
  COMMIT="$COMMIT" CONTROLLER_VERSION="$CONTROLLER_VERSION" RELEASE_TAG="$RELEASE_TAG" ARCH="$ARCH" \
  CONTROLLER_REF="$CONTROLLER_REF" DIGEST="$DIGEST" BASE_VERSION="$BASE_VERSION" BASE_IMAGE="$BASE_IMAGE" \
  BASE_TAG="$BASE_REF_LOCAL" GO_PIN="$GO_PIN" GEOIP="$GEOIP" DBIP_RELEASE="${DBIP_RELEASE:-}" \
  DBIP_URL="${DBIP_URL:-}" DBIP_SHA256="${DBIP_SHA256:-}" NGINX_V="$want_ngx" MODSEC_V="${want_msc#v}" CRS_V="${want_crs#v}" \
  GO_V="$GO_VER" python3 -I - "$RD/build.json" <<'RECORD' ||
import json, os, sys
e = os.environ
def ref(tagged, pinned):  # where it was pushed: repository, tag (if that tag is in the repository), digest
    repo, digest = pinned.split("@")
    return {"repository": repo, "tag": tagged.rsplit(":", 1)[1] if tagged.startswith(repo + ":") else None,
            "digest": digest}
rec = {
    "commit": e["COMMIT"], "controller_version": e["CONTROLLER_VERSION"], "release_tag": e["RELEASE_TAG"],
    "arch": e["ARCH"], "controller": ref(e["CONTROLLER_REF"], e["DIGEST"]),
    "base": dict(ref(e["BASE_TAG"], e["BASE_IMAGE"]), version=e["BASE_VERSION"]),
    "go_image": e["GO_PIN"],
    # the versions the verify step checked in the image (the release's descriptive tag)
    "versions": {"nginx": e["NGINX_V"], "modsecurity": e["MODSEC_V"], "crs": e["CRS_V"], "go": e["GO_V"]},
    "geoip": {"release": e["DBIP_RELEASE"], "url": e["DBIP_URL"], "sha256": e["DBIP_SHA256"]}
             if e["GEOIP"] == "1" else None,
    "sbom": {"controller": "sbom.cdx.json", "base": "sbom-base.cdx.json"},
}
for k in ("controller", "base"):
    d = rec[k]["digest"]
    if not (d.startswith("sha256:") and len(d) == 71):
        sys.exit(f"no digest for the {k}: {rec[k]}")
json.dump(rec, open(sys.argv[1], "w"), indent=2, sort_keys=True)
RECORD
    die "cannot write $RD/build.json"
  echo "build record: $RD/build.json"
  cat <<EOF

Helm values for the ingress-nginx chart:

controller:
  image:
    registry: ${REG_HOST}
    image: ${REGISTRY#*/}/controller
    tag: ${CONTROLLER_TAG}
    digest: ${DIGEST#*@}
    chroot: false

The admission-webhook jobs use a separate image (kube-webhook-certgen, distribution/certgen/build-certgen.sh).
EOF
else
  step "8/8 push skipped (run with --push)"
  echo "local images: $BASE_IMAGE and $CONTROLLER_REF"
fi
exit
}
