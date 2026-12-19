#!/usr/bin/env bash
# Staging of a release build (plan §7 step 1): the multi-arch index of the platform manifests the builds pushed,
# an SBOM and a provenance attestation on each platform manifest, the signature on the index, and the staged
# record that names them. release.yml runs it against the staging packages; test-stage.sh against a
# local registry. What it makes is exactly what distribution/registry/registry.sh verify requires.
#
#   stage.sh index REPO TAG DIGEST...           the index of the platform manifests DIGEST... (linux images of
#                                               different architectures, each in REPO), in platform order, so
#                                               the same builds give the same index; tagged TAG (a staging
#                                               tag, it may move); prints the index digest
#   stage.sh attest REPO DIGEST SBOM PREDICATE  the CycloneDX SBOM and the SLSA v1 provenance PREDICATE
#                                               (provenance.py) on the platform manifest DIGEST
#   stage.sh sign REPO DIGEST                   the signature on the index DIGEST
#   stage.sh record CONTROLLER_INDEX BASE_INDEX BUILD_JSON...
#                                               the staged record (JSON): the builds of one commit, one per
#                                               architecture, and both indexes, after checking that the
#                                               indexes list exactly those platform manifests
#   stage.sh certgen INDEX BUILD_JSON...         the certgen part of the staged record when this release builds
#                                               it (build-certgen.sh's build.json, one per architecture): the
#                                               index INDEX of those builds, published_by_this_release true
#   stage.sh certgen-reuse REPO TAG             the certgen part when a published certgen has the commit's
#                                               tag (the same inputs): the index TAG names and its platform
#                                               digests, published_by_this_release false; verify it with
#                                               registry.sh verify before using it
#   stage.sh pull RECORD controller|base|certgen ARCH LOCAL_REF
#                                               the gate's copy of a staged image: docker pulls the platform
#                                               digest of ARCH from the staged record and tags it LOCAL_REF (the
#                                               test scripts take local names), after checking that LOCAL_REF is
#                                               exactly that digest (and, for the controller, the commit's build
#                                               whose org.opencontainers.image.version is the record's
#                                               release_tag)
#
# Signing: keyless by default (the workflow's GitHub OIDC identity; the job needs id-token: write), or
# SIGN_KEY=FILE and SIGNING_CONFIG=FILE (the tests: a throwaway key without a transparency log).
# REGISTRY_PLAIN_HTTP=1: a local test registry. Needs crane, cosign (distribution/registry/fetch-tools.sh),
# jq, python3; pull needs docker and no signing. Exit 0 ok, 1 failed, 2 usage.
{  # parsed as a whole before it runs: bash reads a script while executing it, and editing a running
   # script made it execute shifted code
set -euo pipefail
die() { echo "ERROR: $*" >&2; exit 1; }
usage() { sed -n '2,/^{  # parsed/p' "$0" | sed '$d; s/^# \{0,1\}//' >&2; exit 2; }
tools() { local t; for t in "$@"; do command -v "$t" >/dev/null || die "missing tool: $t"; done; }
CRANE=(); SIGN=(--yes)
if [ "${REGISTRY_PLAIN_HTTP:-0}" = 1 ]; then CRANE=(--insecure); SIGN+=(--allow-http-registry); fi
if [ -n "${SIGN_KEY:-}" ]; then
  [ -n "${SIGNING_CONFIG:-}" ] || die "SIGN_KEY needs SIGNING_CONFIG"
  SIGN+=(--key "$SIGN_KEY" --signing-config "$SIGNING_CONFIG")
fi
is_digest() { [[ "$1" =~ ^sha256:[0-9a-f]{64}$ ]]; }

platform() { # REPO DIGEST -> os/architecture of a single-platform image (its config)
  local m
  m="$(crane "${CRANE[@]}" manifest "$1@$2")" || die "$1 has no $2"
  jq -e 'has("manifests") | not' <<<"$m" >/dev/null || die "$1@$2 is an index, not a platform image"
  crane "${CRANE[@]}" config "$1@$2" | jq -r '"\(.os)/\(.architecture)"'
}

index() { # REPO TAG DIGEST...
  local repo="$1" tag="$2" d p args=() seen=" " idx got want pairs=""
  shift 2
  [ $# -ge 1 ] || usage
  for d in "$@"; do
    is_digest "$d" || die "not a digest: $d"
    p="$(platform "$repo" "$d")"
    [[ "$p" == linux/* ]] || die "$repo@$d is $p, not a linux image"
    [[ "$seen" != *" $p "* ]] || die "two images for $p"
    seen+="$p "; pairs+="$p $d"$'\n'
  done
  # in platform order, so the same builds always make the same index
  while read -r p d; do args+=(-m "$repo@$d"); done < <(printf '%s' "$pairs" | sort)
  crane "${CRANE[@]}" index append "${args[@]}" -t "$repo:$tag" >/dev/null || die "cannot push the index $repo:$tag"
  idx="$(crane "${CRANE[@]}" digest "$repo:$tag")"
  # the index must list exactly these manifests, each with its platform
  got="$(crane "${CRANE[@]}" manifest "$repo@$idx" | jq -r '.manifests[] | "\(.digest) \(.platform.os)/\(.platform.architecture)"' | sort)"
  want="$(for d in "$@"; do echo "$d $(platform "$repo" "$d")"; done | sort)"
  [ "$got" = "$want" ] || die "the index $repo@$idx lists"$'\n'"$got"$'\n'"instead of"$'\n'"$want"
  echo "$idx"
}

attest() { # REPO DIGEST SBOM PREDICATE
  if [ $# != 4 ] || ! is_digest "$2"; then usage; fi
  if [ ! -s "$3" ] || [ ! -s "$4" ]; then die "no SBOM $3 or predicate $4"; fi
  jq -e '.bomFormat == "CycloneDX"' "$3" >/dev/null || die "$3 is not a CycloneDX SBOM"
  jq -e '.buildDefinition.buildType and .runDetails.builder.id' "$4" >/dev/null || die "$4 is not a SLSA v1 provenance"
  platform "$1" "$2" >/dev/null   # a platform image, not an index
  cosign attest "${SIGN[@]}" --type cyclonedx --predicate "$3" "$1@$2" >/dev/null || die "cannot attest the SBOM of $1@$2"
  cosign attest "${SIGN[@]}" --type slsaprovenance1 --predicate "$4" "$1@$2" >/dev/null ||
    die "cannot attest the provenance of $1@$2"
}

sign() { # REPO DIGEST
  if [ $# != 2 ] || ! is_digest "$2"; then usage; fi
  crane "${CRANE[@]}" manifest "$1@$2" | jq -e 'has("manifests")' >/dev/null || die "$1@$2 is not an index"
  cosign sign "${SIGN[@]}" "$1@$2" >/dev/null || die "cannot sign $1@$2"
}

record() { # CONTROLLER_INDEX BASE_INDEX BUILD_JSON...
  if [ $# -lt 3 ] || ! is_digest "$1" || ! is_digest "$2"; then usage; fi
  local ci="$1" bi="$2" out
  shift 2
  out="$(python3 -I - "$ci" "$bi" "$@" <<'RECORD'
import json, sys
ci, bi, files = sys.argv[1], sys.argv[2], sys.argv[3:]
builds = [json.load(open(f, encoding="utf-8")) for f in files]
same = ("commit", "controller_version", "release_tag", "go_image", "geoip", "versions")
for k in same:
    vals = {json.dumps(b.get(k), sort_keys=True) for b in builds}
    if len(vals) != 1:
        sys.exit(f"the builds differ in {k}: {sorted(vals)} (build again)")
arches = [b["arch"] for b in builds]
if len(set(arches)) != len(arches):
    sys.exit(f"an architecture is built twice: {arches}")
# a release is both architectures (forkline #718: a publish with one missing went out)
if sorted(arches) != ["amd64", "arm64"]:
    sys.exit(f"a release needs exactly amd64 and arm64, the builds are {sorted(arches)}")
def image(kind, idx):
    repos = {b[kind]["repository"] for b in builds}
    if len(repos) != 1:
        sys.exit(f"the {kind} builds were pushed to different repositories: {sorted(repos)}")
    r = {"repository": repos.pop(), "index": idx, "platforms": {b["arch"]: b[kind]["digest"] for b in builds}}
    if kind == "base":
        r["version"] = builds[0]["base"]["version"]
    return r
b0 = builds[0]
# a release is a release build of its commit, never a dev build (<version>-dev.g<commit>)
want = f'{b0["controller_version"]}-xbp.g{b0["commit"][:8]}'
if b0["release_tag"] != want:
    sys.exit(f"the builds are tagged {b0['release_tag']}, not {want}: a release needs build-ingress-nginx.sh --revision release")
print(json.dumps({k: b0[k] for k in same} | {"controller": image("controller", ci), "base": image("base", bi)},
                 indent=2, sort_keys=True))
RECORD
)" || die "the builds do not make one release"
  local kind want got
  for kind in controller base; do
    want="$(jq -r --arg k "$kind" '.[$k].platforms | to_entries[] | .value' <<<"$out" | sort)"
    got="$(crane "${CRANE[@]}" manifest "$(jq -r --arg k "$kind" '.[$k].repository + "@" + .[$k].index' <<<"$out")" |
      jq -r '.manifests[].digest' | sort)" || die "cannot read the $kind index"
    [ "$got" = "$want" ] || die "the $kind index lists other platform manifests than its builds"
  done
  echo "$out"
}

certgen() { # INDEX BUILD_JSON...
  if [ $# -lt 2 ] || ! is_digest "$1"; then usage; fi
  local idx="$1" out got want
  shift
  out="$(python3 -I - "$idx" "$@" <<'CERTGEN'
import json, sys
idx, files = sys.argv[1], sys.argv[2:]
builds = [json.load(open(f, encoding="utf-8")) for f in files]
if any(b.get("kind") != "certgen" for b in builds):
    sys.exit("not every file is a certgen build record")
for k in ("commit", "version", "tag", "go_image", "base_image"):
    if len({b.get(k) for b in builds}) != 1:
        sys.exit(f"the certgen builds differ in {k}")
repos = {b["certgen"]["repository"] for b in builds}
arches = [b["arch"] for b in builds]
if len(repos) != 1 or len(set(arches)) != len(arches):
    sys.exit(f"not one certgen: repositories {sorted(repos)}, architectures {arches}")
print(json.dumps({"repository": repos.pop(), "tag": builds[0]["tag"], "index": idx,
                  "platforms": {b["arch"]: b["certgen"]["digest"] for b in builds},
                  "published_by_this_release": True}, indent=2, sort_keys=True))
CERTGEN
)" || die "the certgen builds do not make one certgen"
  want="$(jq -r '.platforms[]' <<<"$out" | sort)"
  got="$(crane "${CRANE[@]}" manifest "$(jq -r '.repository + "@" + .index' <<<"$out")" | jq -r '.manifests[].digest' | sort)" ||
    die "cannot read the certgen index"
  [ "$got" = "$want" ] || die "the certgen index lists other platform manifests than its builds"
  echo "$out"
}

certgen_reuse() { # REPO TAG
  [ $# = 2 ] || usage
  local idx m
  idx="$(crane "${CRANE[@]}" digest "$1:$2" 2>/dev/null)" || die "$1:$2 does not exist"
  m="$(crane "${CRANE[@]}" manifest "$1@$idx")"
  jq -e 'has("manifests")' <<<"$m" >/dev/null || die "$1:$2 is not a multi-arch index"
  jq --arg r "$1" --arg t "$2" --arg i "$idx" '{repository: $r, tag: $t, index: $i,
    platforms: ([.manifests[] | {key: .platform.architecture, value: .digest}] | from_entries),
    published_by_this_release: false}' <<<"$m"
}

pull() { # RECORD KIND ARCH LOCAL_REF
  if [ $# != 4 ] || [ ! -s "$1" ] || { [ "$2" != controller ] && [ "$2" != base ] && [ "$2" != certgen ]; }; then usage; fi
  local repo d commit got label rtag
  repo="$(jq -r --arg k "$2" '.[$k].repository' "$1")"
  d="$(jq -r --arg k "$2" --arg a "$3" '.[$k].platforms[$a] // empty' "$1")"
  commit="$(jq -r .commit "$1")"
  is_digest "$d" || die "the staged record has no $2 for $3"
  docker pull -q "$repo@$d" >/dev/null || die "cannot pull $repo@$d"
  docker tag "$repo@$d" "$4"
  # the local name must be that very digest: docker records the manifest it pulled among the repo digests
  got="$(docker image inspect -f '{{range .RepoDigests}}{{println .}}{{end}}' "$4")"
  grep -qxF "$repo@$d" <<<"$got" || die "$4 is not $repo@$d (repo digests: $(tr '\n' ' ' <<<"$got"))"
  [ "$(docker image inspect -f '{{.Os}}/{{.Architecture}}' "$4")" = "linux/$3" ] || die "$4 is not a linux/$3 image"
  if [ "$2" = controller ]; then
    label="$(docker image inspect -f '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$4")"
    [ "$label" = "$commit" ] || die "$4 is a build of '$label', the staged record of $commit"
    rtag="$(jq -r .release_tag "$1")"
    label="$(docker image inspect -f '{{index .Config.Labels "org.opencontainers.image.version"}}' "$4")"
    [ "$label" = "$rtag" ] || die "$4 is tagged '$label' by its build, the staged record says $rtag"
  fi
  echo "$4 = $repo@$d"
}

[ $# -ge 1 ] || usage
cmd="$1"; shift
case "$cmd" in
  pull) tools docker jq; pull "$@" ;;
  certgen) tools crane jq python3; certgen "$@" ;;
  certgen-reuse) tools crane jq; certgen_reuse "$@" ;;
  index) tools crane jq; [ $# -ge 3 ] || usage; index "$@" ;;
  attest) tools crane cosign jq; attest "$@" ;;
  sign) tools crane cosign jq; sign "$@" ;;
  record) tools crane jq python3; record "$@" ;;
  *) usage ;;
esac
exit
}
