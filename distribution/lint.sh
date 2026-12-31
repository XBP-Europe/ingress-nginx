#!/usr/bin/env bash
# Static checks of the distribution tooling (run in CI; run locally before committing): ShellCheck on every
# script under distribution/, YAML syntax of distribution/ and .github/, JSON syntax of distribution/ and .github/,
# luacheck on the controller's Lua (rootfs/etc/nginx/lua, .luacheckrc, as upstream's hack/verify-lualint.sh) and no
# shared-dict incr() in it,
# actionlint on the workflows (with ShellCheck on their run: blocks), and whether each job calling one of our
# reusable workflows grants the permissions its jobs ask for (ci/workflow-permissions.py: GitHub refuses such a
# run at startup, which nothing else catches).
# Tools run as digest-pinned containers. The upstream code has its own checks (make static-check).
{  # parsed as a whole before it runs: bash reads a script while executing it, and editing a running
   # script made it execute shifted code
set -uo pipefail
cd "$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --show-toplevel)" || exit 1
SHELLCHECK=koalaman/shellcheck:v0.12.0@sha256:58f379f5dc85dd049c9795f66706745f7cf9c8638f5149f4a5b87c0d42de4149
YQ=mikefarah/yq:4.55.1@sha256:fa87b3ad7c976c0bed64906caf15d7038da29b47d70259a613aa7694de6dc71b
LUACHECK=ghcr.io/lunarmodules/luacheck:v1.2.0@sha256:46601a794d24e86dda2a94d957cfba6a451db7c0f4f61f8abe04c4fcd5184e0f
ACTIONLINT=docker.io/rhysd/actionlint:1.7.12@sha256:b1934ee5f1c509618f2508e6eb47ee0d3520686341fec936f3b79331f9315667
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
echo "==> luacheck (rootfs/etc/nginx/lua)"
# the globals and options of upstream's hack/verify-lualint.sh; .luacheckrc excludes the tests
# (--globals takes a list: the next option ends it, or it swallows the directory)
docker run --rm -v "$PWD:/mnt" -w /mnt "$LUACHECK" --codes \
  --globals lua_ingress configuration balancer monitor certificate tcp_udp_configuration tcp_udp_balancer \
  --no-max-comment-line-length -q rootfs/etc/nginx/lua/ || rc=1
echo "==> no shared-dict incr() in the controller's Lua"
# shdict:incr() with an init value can add a key that get() then cannot find after a crc32 collision
# (lua-nginx-module #2573, stream-lua-nginx-module #438, open on 2026-12-31). The controller's Lua does not use
# incr(), so the bug does not reach it; this keeps it so until our build has the fix (the tests may use it).
if git grep -n -E ':incr[[:space:]]*\(' -- 'rootfs/etc/nginx/lua/' ':!rootfs/etc/nginx/lua/test/'; then
  echo "shared-dict incr() in the controller's Lua (above): see lua-nginx-module #2573 first"; rc=1
fi
echo "==> actionlint (.github/workflows)"
docker run --rm -v "$PWD:/repo" -w /repo "$ACTIONLINT" -no-color || rc=1
echo "==> reusable workflows: each caller grants what the called workflow's jobs ask for"
wfj="$(mktemp -d)"
for f in $(git ls-files '.github/workflows/*.yml' '.github/workflows/*.yaml'); do
  docker run --rm -v "$PWD:/mnt" -w /mnt "$YQ" -o=json eval '.' "$f" > "$wfj/${f##*/}.json" || { echo "yq failed on $f"; rc=1; }
done
python3 -I distribution/ci/workflow-permissions.py "$wfj" || rc=1
rm -rf "$wfj"
echo "==> JSON"
mapfile -t jsons < <(git ls-files 'distribution/*.json' '.github/*.json')
for f in "${jsons[@]}"; do python3 -c 'import json,sys;json.load(open(sys.argv[1]))' "$f" 2>/dev/null || { echo "JSON error in $f"; rc=1; }; done
echo "${#jsons[@]} files"
[ "$rc" = 0 ] && echo "lint ok" || echo "ERROR: lint failed"
exit "$rc"
}
