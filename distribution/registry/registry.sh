#!/usr/bin/env bash
# The registry layer of the release (plan §7): copies by digest with every signature and attestation, checks
# a copy, tags without ever moving a release tag, and verifies what a release must carry. It works on any OCI
# registry: ghcr.io (no OCI referrers API: cosign and oras use the referrers tag schema `sha256-<digest>`),
# Artifact Registry (referrers API), or a local registry in the tests.
#
#   registry.sh copy SRC_REPO DST_REPO DIGEST        the index (or manifest) DIGEST, its platform manifests and
#                                                    every referrer of each (signatures, SBOMs, provenance, the
#                                                    gate and chart attestations); a referrer DST holds but its
#                                                    subject's referrers tag index lacks is listed there again
#                                                    (reindex below); then check-copy; all again
#                                                    after a failure, up to 5 times (a copy is idempotent, and
#                                                    ghcr.io answered 404 for a manifest oras cp had just pushed
#                                                    into a package that push created; COPY_RETRY_SECONDS, 15:
#                                                    the first pause, the next ones longer)
#   registry.sh check-copy SRC_REPO DST_REPO DIGEST  DST has DIGEST, the same platform digests, and every
#                                                    referrer SRC has, by digest, on the same subject
#   registry.sh referrers REPO DIGEST                "<subject> <referrer> <artifact type> <predicate type>"
#                                                    for DIGEST and each of its platform manifests
#   registry.sh tag REPO DIGEST TAG                  tag DIGEST; a TAG on the same digest is fine, a TAG on
#                                                    another digest stops with an error (release tags never move)
#   registry.sh move-tag REPO DIGEST TAG             the moving tag (v<version>): set to DIGEST, wherever it was
#   registry.sh verify REPO DIGEST                   a signature on DIGEST, and an SBOM (CycloneDX) and a
#                                                    provenance (SLSA v1) attestation on each platform manifest,
#                                                    all from the expected signer
#
# Signer: VERIFY_KEY=FILE (a public key; the tests), or VERIFY_IDENTITY and VERIFY_ISSUER (keyless: the
# release workflow's certificate identity and the GitHub Actions OIDC issuer, plan §7 step 1), or
# VERIFY_IDENTITY_REGEXP and VERIFY_ISSUER (the release workflow on any maintained branch: a published
# certgen that a later release reuses).
# REGISTRY_PLAIN_HTTP=1: the registries speak plain HTTP (a local test registry only).
# Needs crane, oras, cosign (distribution/registry/fetch-tools.sh), jq. Exit 0 ok, 1 failed, 2 usage.
{  # parsed as a whole before it runs: bash reads a script while executing it, and editing a running
   # script made it execute shifted code
set -euo pipefail
die() { echo "ERROR: $*" >&2; exit 1; }
usage() { sed -n '2,/^{  # parsed/p' "$0" | sed '$d; s/^# \{0,1\}//' >&2; exit 2; }
for t in crane oras cosign jq; do command -v "$t" >/dev/null || die "missing tool: $t"; done
ORAS_FROM=(); ORAS_TO=(); ORAS_ONE=(); COSIGN_NET=()
if [ "${REGISTRY_PLAIN_HTTP:-0}" = 1 ]; then
  ORAS_FROM=(--from-plain-http); ORAS_TO=(--to-plain-http); ORAS_ONE=(--plain-http); COSIGN_NET=(--allow-http-registry)
fi
is_digest() { [[ "$1" =~ ^sha256:[0-9a-f]{64}$ ]]; }
need() { # COUNT POSITION ARGS...: exactly COUNT arguments, the one at POSITION a digest
  local n="$1" p="$2"; shift 2
  if [ $# != "$n" ] || ! is_digest "${!p}"; then usage; fi
}

children() { # REPO DIGEST -> the platform manifest digests of an index (nothing for a single manifest)
  crane manifest "$1@$2" | jq -r 'select(.manifests) | .manifests[].digest'
}

referrers() { # REPO DIGEST
  local d
  for d in "$2" $(children "$1" "$2"); do
    oras discover "${ORAS_ONE[@]}" --format json "$1@$d" |
      jq -r --arg s "$d" '.referrers[]? | [$s, .digest, (.artifactType // "-"),
        (.annotations["dev.sigstore.bundle.predicateType"] // "-")] | join(" ")'
  done | sort
}

check_copy() { # SRC DST DIGEST
  local src="$1" dst="$2" d="$3" got
  got="$(crane digest "$dst@$d" 2>/dev/null)" || die "$dst has no $d"
  [ "$got" = "$d" ] || die "$dst@$d resolves to $got"
  [ "$(children "$src" "$d")" = "$(children "$dst" "$d")" ] || die "$dst@$d lists other platform manifests"
  local missing
  missing="$(comm -23 <(referrers "$src" "$d" | cut -d' ' -f1,2) <(referrers "$dst" "$d" | cut -d' ' -f1,2))"
  [ -z "$missing" ] || die "$dst lacks referrers of $src (subject referrer):"$'\n'"$missing"
  echo "copy ok: $dst@$d, $(children "$dst" "$d" | wc -l) platform manifest(s), $(referrers "$dst" "$d" | wc -l) referrer(s)"
}

reindex() { # SRC DST DIGEST
  # Without the referrers API (ghcr.io) a client lists each referrer in its subject's referrers tag index
  # sha256-<hex>. A copy that broke off there left a referrer in DST that this index lacked, and oras cp skips
  # what exists, so it never listed it again. Here each such index is extended by the referrers of SRC that
  # DST holds but does not list; an entry is never removed (a signature made on DST stays).
  local s r tag cur add new tmp subjects
  subjects="$(comm -23 <(referrers "$1" "$3" | cut -d' ' -f1,2) <(referrers "$2" "$3" | cut -d' ' -f1,2) |
    while read -r s r; do if crane digest "$2@$r" >/dev/null 2>&1; then echo "$s"; fi; done | sort -u)"
  for s in $subjects; do
    tag="sha256-${s#sha256:}"; cur='[]'
    # a registry may resolve the missing tag sha256-<hex> to the subject sha256:<hex> itself
    if [ "$(crane digest "$2:$tag" 2>/dev/null)" != "$s" ]; then
      cur="$(crane manifest "$2:$tag" 2>/dev/null |
        jq -c 'if .mediaType == "application/vnd.oci.image.index.v1+json" then .manifests // [] else [] end')" || cur='[]'
      [ -n "$cur" ] || cur='[]'
    fi
    add='[]'
    for r in $(oras discover "${ORAS_ONE[@]}" --format json "$1@$s" | jq -r '.referrers[]?.digest'); do
      crane digest "$2@$r" >/dev/null 2>&1 || continue
      add="$(oras discover "${ORAS_ONE[@]}" --format json "$1@$s" | jq -c --arg r "$r" --argjson a "$add" \
        '$a + [.referrers[] | select(.digest == $r) |
               {mediaType, digest, size, artifactType, annotations} | with_entries(select(.value != null))]')"
    done
    new="$(jq -c --argjson a "$add" '. as $c | $c + [$a[] | select(.digest as $d | $c | all(.digest != $d))]' <<<"$cur")"
    [ "$(jq length <<<"$new")" != "$(jq length <<<"$cur")" ] || continue
    tmp="$(mktemp)"
    jq -n --argjson m "$new" '{schemaVersion: 2, mediaType: "application/vnd.oci.image.index.v1+json", manifests: $m}' > "$tmp"
    if ! oras manifest push "${ORAS_ONE[@]}" --media-type application/vnd.oci.image.index.v1+json "$2:$tag" "$tmp" >/dev/null; then
      rm -f "$tmp"; echo "cannot write the referrers index $2:$tag" >&2; return 1
    fi
    rm -f "$tmp"
    echo "referrers index $2:$tag: $(jq length <<<"$cur") -> $(jq length <<<"$new") referrer(s)"
  done
}

copy() { # SRC DST DIGEST
  local i
  for i in 1 2 3 4 5; do
    # check_copy in a subshell: its die ends this attempt, not the script
    if oras cp -r "${ORAS_FROM[@]}" "${ORAS_TO[@]}" "$1@$3" "$2@$3" >/dev/null && reindex "$@" && (check_copy "$@"); then
      return
    fi
    [ "$i" = 5 ] && break
    echo "copy $1@$3 -> $2: attempt $i failed, again in $((i * ${COPY_RETRY_SECONDS:-15}))s" >&2
    sleep "$((i * ${COPY_RETRY_SECONDS:-15}))"
  done
  die "cannot copy $1@$3 to $2 (5 attempts)"
}

tag() { # REPO DIGEST TAG
  local cur
  if cur="$(crane digest "$1:$3" 2>/dev/null)"; then
    [ "$cur" = "$2" ] || die "$1:$3 is $cur, not $2: a release tag never moves"
    echo "tag ok: $1:$3 is $2 already"; return
  fi
  crane tag "$1@$2" "$3" >/dev/null 2>&1 || die "cannot tag $1@$2 as $3"
  [ "$(crane digest "$1:$3")" = "$2" ] || die "$1:$3 does not resolve to $2 after tagging"
  echo "tagged: $1:$3 -> $2"
}

verify() { # REPO DIGEST
  local signer=() d
  if [ -n "${VERIFY_KEY:-}" ]; then
    signer=(--key "$VERIFY_KEY" --insecure-ignore-tlog)
  elif [ -n "${VERIFY_IDENTITY:-}" ] && [ -n "${VERIFY_ISSUER:-}" ]; then
    signer=(--certificate-identity "$VERIFY_IDENTITY" --certificate-oidc-issuer "$VERIFY_ISSUER")
  elif [ -n "${VERIFY_IDENTITY_REGEXP:-}" ] && [ -n "${VERIFY_ISSUER:-}" ]; then
    signer=(--certificate-identity-regexp "$VERIFY_IDENTITY_REGEXP" --certificate-oidc-issuer "$VERIFY_ISSUER")
  else
    die "set VERIFY_KEY, or VERIFY_IDENTITY (or VERIFY_IDENTITY_REGEXP) and VERIFY_ISSUER"
  fi
  cosign verify "${signer[@]}" "${COSIGN_NET[@]}" "$1@$2" >/dev/null 2>&1 || die "no valid signature on $1@$2"
  echo "signature ok: $2"
  for d in $(children "$1" "$2"); do
    for type in cyclonedx slsaprovenance1; do
      cosign verify-attestation "${signer[@]}" "${COSIGN_NET[@]}" --type "$type" "$1@$d" >/dev/null 2>&1 ||
        die "no valid $type attestation on $1@$d"
    done
    echo "attestations ok: $d (SBOM, provenance)"
  done
}

cmd="${1:-}"; shift || true
case "$cmd" in
  copy) need 3 3 "$@"; copy "$@" ;;
  check-copy) need 3 3 "$@"; check_copy "$@" ;;
  referrers) need 2 2 "$@"; referrers "$@" ;;
  tag) need 3 2 "$@"; tag "$@" ;;
  move-tag)
    need 3 2 "$@"
    crane tag "$1@$2" "$3" >/dev/null 2>&1 || die "cannot tag $1@$2 as $3"
    [ "$(crane digest "$1:$3")" = "$2" ] || die "$1:$3 does not resolve to $2"
    echo "moved: $1:$3 -> $2" ;;
  verify) need 2 2 "$@"; verify "$@" ;;
  *) usage ;;
esac
exit
}
