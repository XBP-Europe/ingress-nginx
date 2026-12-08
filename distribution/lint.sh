#!/usr/bin/env bash
# Static checks of the distribution tooling (run in CI; run locally before committing): ShellCheck on every
# script under distribution/, YAML syntax of distribution/ and .github/, JSON syntax of distribution/ and .github/.
# Tools run as digest-pinned containers. The upstream code has its own checks (make static-check).
{  # parsed as a whole before it runs: bash reads a script while executing it, and editing a running
   # script made it execute shifted code
set -uo pipefail
cd "$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --show-toplevel)" || exit 1
SHELLCHECK=koalaman/shellcheck:v0.11.0@sha256:61862eba1fcf09a484ebcc6feea46f1782532571a34ed51fedf90dd25f925a8d
YQ=mikefarah/yq:4.47.2@sha256:76def1f56f456ecc1c3173ea275218ee17139bc2018c5a07887b15afd88ec03e
rc=0
mapfile -t scripts < <(git ls-files 'distribution/*.sh')
echo "==> shellcheck (${#scripts[@]} scripts)"
docker run --rm -v "$PWD:/mnt" -w /mnt "$SHELLCHECK" -S warning -f gcc "${scripts[@]}" || rc=1
echo "==> YAML"
# A chart's templates/ hold Helm templates, not plain YAML
mapfile -t yamls < <(git ls-files 'distribution/*.yml' 'distribution/*.yaml' '.github/*.yml' '.github/*.yaml' | grep -v '/templates/')
tmp="$(mktemp)"
for f in "${yamls[@]}"; do
  docker run --rm -v "$PWD:/mnt" -w /mnt "$YQ" eval 'true' "$f" >/dev/null 2>"$tmp" || { echo "YAML error in $f: $(cat "$tmp")"; rc=1; }
done; rm -f "$tmp"
echo "${#yamls[@]} files"
echo "==> JSON"
mapfile -t jsons < <(git ls-files 'distribution/*.json' '.github/*.json')
for f in "${jsons[@]}"; do python3 -c 'import json,sys;json.load(open(sys.argv[1]))' "$f" 2>/dev/null || { echo "JSON error in $f"; rc=1; }; done
echo "${#jsons[@]} files"
[ "$rc" = 0 ] && echo "lint ok" || echo "ERROR: lint failed"
exit "$rc"
}
