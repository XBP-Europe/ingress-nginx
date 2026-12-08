#!/usr/bin/env bash
# Tests of the registry layer (registry.sh, plan §7 step 6) against a local registry (registry:2.8.3, pinned
# by digest, on 127.0.0.1 only; like ghcr.io it has no OCI referrers API, so signatures and attestations take
# the referrers tag schema). Throwaway two-platform images are built with crane, signed and attested with a
# throwaway cosign key (no transparency log), and then:
#   - a copy keeps every digest and brings the index signature and each platform's SBOM and provenance;
#   - copying again changes nothing;
#   - a copy whose oras cp pushes and then fails (as on ghcr.io for a package that push created) is retried;
#   - the copy verifies; a wrong key, an unsigned index and a platform without provenance do not;
#   - a copy without its referrers fails check-copy;
#   - a tag on the same digest is fine, a tag on another digest fails, the moving tag moves.
# Keyless signing (the release workflow's identity) needs GitHub's OIDC token and is not covered here.
#
#   distribution/registry/test-registry.sh        tools from fetch-tools.sh into distribution/registry/work/bin
#
# Exit 0 when every case passes. Log: distribution/registry/work/test-<time>.log.
{  # parsed as a whole before it runs: bash reads a script while executing it, and editing a running
   # script made it execute shifted code
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REGISTRY_IMAGE=registry:2.8.3@sha256:a3d8aaa63ed8681a604f1dea0aa03f100d5895b6a58ace528858a7b332415373
WORK="$HERE/work"; mkdir -p "$WORK"
LOG="$WORK/test-$(date -u +%Y%m%dT%H%M%S).log"
"$HERE/fetch-tools.sh" "$WORK/bin" >/dev/null
export PATH="$WORK/bin:$PATH" REGISTRY_PLAIN_HTTP=1 COSIGN_PASSWORD=""
T="$(mktemp -d)"; NAME="xbp-registry-test-$$"
# shellcheck disable=SC2317  # called by the trap
cleanup() { docker rm -f "$NAME" >/dev/null 2>&1 || true; rm -rf "$T"; }
trap cleanup EXIT
docker run -d --name "$NAME" -p 127.0.0.1::5000 "$REGISTRY_IMAGE" >/dev/null
PORT="$(docker port "$NAME" 5000/tcp | head -1 | sed 's/.*://')"
H="localhost:$PORT"
for _ in $(seq 1 30); do curl -fsS "http://$H/v2/" >/dev/null 2>&1 && break; sleep 1; done
curl -fsS "http://$H/v2/" >/dev/null || { echo "the test registry did not start" >&2; exit 1; }

REG="$HERE/registry.sh"; pass=0; fail=0
cd "$T"
cosign generate-key-pair >/dev/null 2>&1; cosign generate-key-pair --output-key-prefix other >/dev/null 2>&1
cosign signing-config create --out sc.json >/dev/null 2>&1    # no transparency log, no timestamps
SIGN=(--key cosign.key --signing-config sc.json --allow-http-registry -y)
echo '{"bomFormat":"CycloneDX","specVersion":"1.6","components":[]}' > sbom.json
echo '{"buildDefinition":{"buildType":"https://example.com/test"},"runDetails":{"builder":{"id":"test"}}}' > prov.json

image() { # REPO NAME [provenance|no-provenance|unsigned] -> the index digest
  local a d idx
  for a in amd64 arm64; do
    echo "$2 $a" > "payload-$2-$a"; tar -cf "layer-$2-$a.tar" "payload-$2-$a"
    crane append -f "layer-$2-$a.tar" -t "$1:$2-$a" >/dev/null 2>&1
    crane mutate "$1:$2-$a" --set-platform "linux/$a" -t "$1:$2-$a" >/dev/null 2>&1
  done
  crane index append -m "$1:$2-amd64" -m "$1:$2-arm64" -t "$1:$2" >/dev/null 2>&1
  idx="$(crane digest "$1:$2")"
  [ "${3:-}" = unsigned ] && { echo "$idx"; return; }
  cosign sign "${SIGN[@]}" "$1@$idx" >/dev/null 2>&1
  for d in $(crane manifest "$1@$idx" | jq -r '.manifests[].digest'); do
    cosign attest "${SIGN[@]}" --type cyclonedx --predicate sbom.json "$1@$d" >/dev/null 2>&1
    [ "${3:-}" = no-provenance ] || cosign attest "${SIGN[@]}" --type slsaprovenance1 --predicate prov.json "$1@$d" >/dev/null 2>&1
  done
  echo "$idx"
}
case_() { # NAME expect-ok|expect-fail COMMAND...
  local name="$1" want="$2" rc=0; shift 2
  { echo "== $name"; "$@"; } >> "$LOG" 2>&1 || rc=$?
  if { [ "$want" = expect-ok ] && [ "$rc" = 0 ]; } || { [ "$want" = expect-fail ] && [ "$rc" = 1 ]; }; then
    pass=$((pass + 1)); echo "ok    $name"
  else
    fail=$((fail + 1)); echo "FAIL  $name (exit $rc)"
  fi
}

S="$H/staging/controller"; P="$H/ingress-nginx/controller"
A="$(image "$S" a)"; B="$(image "$S" b)"; U="$(image "$S" u unsigned)"; N="$(image "$S" n no-provenance)"
case_ "copy keeps the digests and brings 5 referrers" expect-ok \
  sh -c "'$REG' copy '$S' '$P' '$A' | tee -a /dev/stderr | grep -q '2 platform manifest(s), 5 referrer(s)'"
case_ "copying again changes nothing" expect-ok "$REG" copy "$S" "$P" "$A"
# an oras that copies and then fails once, as ghcr.io's 404 for a manifest just pushed into a new package
mkdir flaky
cat > flaky/oras <<'EOF'
#!/usr/bin/env bash
if [ "$1" = cp ] && [ ! -e "$FLAKY_MARK" ]; then
  : > "$FLAKY_MARK"; "$REAL_ORAS" "$@" >/dev/null || true
  echo "Error response from registry: sha256:0000: not found" >&2; exit 1
fi
exec "$REAL_ORAS" "$@"
EOF
chmod +x flaky/oras
# shellcheck disable=SC2317  # called by case_
flaky_copy() {
  local rc=0
  env PATH="$T/flaky:$PATH" REAL_ORAS="$(command -v oras)" FLAKY_MARK="$T/flaky.mark" COPY_RETRY_SECONDS=1 \
    "$REG" copy "$S" "$H/flaky/controller" "$A" > flaky.out 2>&1 || rc=$?
  cat flaky.out
  [ "$rc" = 0 ] && [ -e "$T/flaky.mark" ] && grep -q 'attempt 1 failed' flaky.out &&
    grep -q '2 platform manifest(s), 5 referrer(s)' flaky.out
}
case_ "a copy that fails once is retried" expect-ok flaky_copy
case_ "the copy verifies (signature, SBOM and provenance per platform)" expect-ok env VERIFY_KEY=cosign.pub "$REG" verify "$P" "$A"
case_ "a wrong key does not verify" expect-fail env VERIFY_KEY=other.pub "$REG" verify "$P" "$A"
"$REG" copy "$S" "$P" "$U" >> "$LOG" 2>&1; "$REG" copy "$S" "$P" "$N" >> "$LOG" 2>&1
case_ "an unsigned index does not verify" expect-fail env VERIFY_KEY=cosign.pub "$REG" verify "$P" "$U"
case_ "a platform without provenance does not verify" expect-fail env VERIFY_KEY=cosign.pub "$REG" verify "$P" "$N"
crane copy "$S@$B" "$H/bare/controller@$B" >/dev/null 2>&1
case_ "a copy without its referrers fails check-copy" expect-fail "$REG" check-copy "$S" "$H/bare/controller" "$B"
case_ "a new tag" expect-ok "$REG" tag "$P" "$A" v1.15.19-xbp.1
case_ "the same tag on the same digest" expect-ok "$REG" tag "$P" "$A" v1.15.19-xbp.1
"$REG" copy "$S" "$P" "$B" >> "$LOG" 2>&1
case_ "a release tag never moves" expect-fail "$REG" tag "$P" "$B" v1.15.19-xbp.1
case_ "the moving tag moves" expect-ok sh -c "'$REG' move-tag '$P' '$A' v1.15.19 && '$REG' move-tag '$P' '$B' v1.15.19 && [ \"\$(crane digest '$P:v1.15.19')\" = '$B' ]"
echo "$pass of $((pass + fail)) cases pass (log: $LOG)"
[ "$fail" = 0 ]
exit
}
