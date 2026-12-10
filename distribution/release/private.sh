#!/usr/bin/env bash
# The staging packages must not be pullable without credentials: a staged build that its gate then refuses is
# signed by the release workflow like a release. GitHub never turns a public package private (a staging package
# created public stays public; the fix is to delete it and let the next release create it private), so the
# release checks it on every staging push.
#
#   distribution/release/private.sh REF...      REF: <repository>@<digest>, each must refuse an anonymous pull
#
# Needs crane. Exit 0 when every REF refuses, 1 otherwise, 2 usage.
{  # parsed as a whole before it runs: bash reads a script while executing it, and editing a running
   # script made it execute shifted code
set -euo pipefail
[ $# -ge 1 ] || { sed -n '2,/^# Needs/p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
anon="$(mktemp -d)"; trap 'rm -rf "$anon"' EXIT
echo '{}' > "$anon/config.json"
rc=0
for ref in "$@"; do
  [[ "$ref" =~ ^[^@]+@sha256:[0-9a-f]{64}$ ]] || { echo "not <repository>@<digest>: $ref" >&2; exit 2; }
  if out="$(DOCKER_CONFIG="$anon" crane digest "$ref" 2>&1)"; then
    echo "ERROR: $ref is pullable without credentials: delete the package (GitHub never makes a public package private) and push again" >&2
    rc=1
  elif grep -qE 'UNAUTHORIZED|DENIED|401|403|authentication required' <<<"$out"; then
    echo "private: ${ref%@*}"
  else
    echo "ERROR: cannot tell whether $ref is private: $out" >&2
    rc=1
  fi
done
exit "$rc"
}
