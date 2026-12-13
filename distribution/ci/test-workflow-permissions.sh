#!/usr/bin/env bash
# Tests of workflow-permissions.py (each caller of a reusable workflow grants what its jobs ask for), on
# workflows written as the JSON lint.sh's yq makes of them, in a temporary directory.
#   distribution/ci/test-workflow-permissions.sh       needs python3
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
pass=0; fail=0
case_() { # NAME expect-ok|expect-fail [TEXT the output must have]; the workflows: files written into $T/w before
  local name="$1" want="$2" text="${3:-}" rc=0
  python3 -I "$HERE/workflow-permissions.py" "$T/w" > "$T/out" 2>&1 || rc=$?
  if { [ "$want" = expect-ok ] && [ "$rc" = 0 ]; } || { [ "$want" = expect-fail ] && [ "$rc" = 1 ]; } &&
     { [ -z "$text" ] || grep -qF -- "$text" "$T/out"; }; then
    pass=$((pass + 1)); echo "ok    $name"
  else
    fail=$((fail + 1)); echo "FAIL  $name (exit $rc)"; sed 's/^/        /' "$T/out"
  fi
  rm -rf "$T/w"
}
w() { mkdir -p "$T/w"; printf '%s\n' "$2" > "$T/w/$1.json"; }   # FILE JSON

w a.yml '{"permissions": {}, "jobs": {"c": {"uses": "./.github/workflows/b.yml", "permissions": {"contents": "read", "packages": "write"}}}}'
w b.yml '{"permissions": {}, "jobs": {"x": {"permissions": {"contents": "read"}}, "y": {"permissions": {"packages": "write"}}}}'
case_ "a caller granting what every job asks for" expect-ok "a.yml job c -> b.yml: ok"

w a.yml '{"permissions": {}, "jobs": {"c": {"uses": "./.github/workflows/b.yml", "permissions": {"contents": "read"}}}}'
w b.yml '{"permissions": {}, "jobs": {"x": {"permissions": {"contents": "read"}}, "p": {"permissions": {"attestations": "write"}}}}'
case_ "a scope one job asks for and the caller lacks (the os-refresh incident)" expect-fail \
  "a.yml job c: calls b.yml, whose jobs ask for 'attestations: write', but it grants 'attestations: none'"

w a.yml '{"permissions": {}, "jobs": {"c": {"uses": "./.github/workflows/b.yml", "permissions": {"contents": "write"}}}}'
w b.yml '{"jobs": {"x": {"permissions": {"contents": "read"}}}}'
case_ "a higher level than asked is enough" expect-ok

# a job of the callee that calls a workflow itself: its token is the callee's top-level permissions when declared
w a.yml '{"permissions": {}, "jobs": {"c": {"uses": "./.github/workflows/x.yml", "permissions": {"contents": "read"}}}}'
w x.yml '{"permissions": {"contents": "write"}, "jobs": {"n": {"uses": "./.github/workflows/y.yml"}}}'
w y.yml '{"jobs": {"j": {"permissions": {"contents": "read"}}}}'
case_ "a nested call without its own permissions runs with the callee's top-level ones" expect-fail \
  "a.yml job c: calls x.yml, whose jobs ask for 'contents: write', but it grants 'contents: read'"
w a.yml '{"permissions": {}, "jobs": {"c": {"uses": "./.github/workflows/x.yml", "permissions": {"packages": "read"}}}}'
w x.yml '{"jobs": {"n": {"uses": "./.github/workflows/y.yml"}}}'
w y.yml '{"jobs": {"j": {"permissions": {"packages": "write"}}}}'
case_ "  … and without them, what the nested workflow asks for (it inherits the caller's token)" expect-fail \
  "a.yml job c: calls x.yml, whose jobs ask for 'packages: write', but it grants 'packages: read'"

w a.yml '{"permissions": {}, "jobs": {"c": {"uses": "./.github/workflows/b.yml", "permissions": {"contents": "read"}}}}'
w b.yml '{"permissions": {"contents": "write"}, "jobs": {"x": {"permissions": {"contents": "read"}}}}'
case_ "the callee's top-level permissions count, also when every job declares its own" expect-fail \
  "a.yml job c: calls b.yml, whose jobs ask for 'contents: write', but it grants 'contents: read'"

w a.yml '{"permissions": {}, "jobs": {"c": {"uses": "$/.github/workflows/b.yml", "permissions": {}}}}'
w b.yml '{"jobs": {"x": {"permissions": {"contents": "read"}}}}'
case_ "a call in GitHub's self-repository form (\$/) is checked too" expect-fail "a.yml job c: calls b.yml, whose jobs ask for 'contents: read'"

w a.yaml '{"permissions": {}, "jobs": {"c": {"uses": "./.github/workflows/b.yaml", "permissions": {}}}}'
w b.yaml '{"jobs": {"x": {"permissions": {"issues": "write"}}}}'
case_ "workflows saved as .yaml are checked" expect-fail "a.yaml job c: calls b.yaml, whose jobs ask for 'issues: write'"

w a.yml '{"jobs": {"c": {"uses": "./.github/workflows/b.yml"}}}'
w b.yml '{"jobs": {"x": {"permissions": {"contents": "read"}}}}'
case_ "a caller with no permissions anywhere (the repository's default token) is listed" expect-fail \
  "a.yml job c: calls b.yml with the repository's default token"
w a.yml '{"permissions": {"contents": "read"}, "jobs": {"c": {"uses": "./.github/workflows/b.yml"}}}'
w b.yml '{"jobs": {"x": {"permissions": {"contents": "read"}}}}'
case_ "  … the workflow's top-level permissions are the job's grant" expect-ok

w a.yml '{"permissions": {}, "jobs": {"c": {"uses": "./.github/workflows/b.yml", "permissions": {"contents": "write", "packages": "write"}}}}'
w b.yml '{"jobs": {"x": {"permissions": "write-all"}}}'
case_ "a callee job with write-all needs write-all" expect-fail "every scope (write-all)"
w a.yml '{"permissions": {}, "jobs": {"c": {"uses": "./.github/workflows/b.yml", "permissions": "write-all"}}}'
w b.yml '{"jobs": {"x": {"permissions": "write-all"}}}'
case_ "  … which write-all grants" expect-ok
w a.yml '{"permissions": {}, "jobs": {"c": {"uses": "./.github/workflows/b.yml", "permissions": "read-all"}}}'
w b.yml '{"jobs": {"x": {"permissions": {"contents": "read", "artifact-metadata": "read"}}}}'
case_ "read-all grants every scope at read, artifact-metadata too" expect-ok
w a.yml '{"permissions": {}, "jobs": {"c": {"uses": "./.github/workflows/b.yml", "permissions": "read-all"}}}'
w b.yml '{"jobs": {"x": {"permissions": {"artifact-metadata": "write"}}}}'
case_ "  … not at write" expect-fail "'artifact-metadata: write', but it grants 'artifact-metadata: read'"

echo "$pass of $((pass + fail)) cases pass"
[ "$fail" = 0 ]
