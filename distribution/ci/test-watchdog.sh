#!/usr/bin/env bash
# Tests of the watchdog (watchdog.sh, plan §8) against a stub gh (fixture JSON per API path), a stub crane
# (the public tags' digests) and a throwaway git remote with release reservations:
#   - everything in order: scheduled successes in time, os-refresh not there yet, releases published (on the
#     record's digest), abandoned, withdrawn or reserved < 6 h ago, tracking issues acknowledged: exit 0;
#   - each of these fails: a nightly success 30 h old, a disabled cve-check, a reservation 10 h old that is
#     neither published nor abandoned, a published release whose public tag is another digest, an
#     unacknowledged tracking issue; a pull request named "CI: …" is no tracking issue.
#
#   distribution/ci/test-watchdog.sh
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
git config --global user.name test; git config --global user.email test@example.invalid
git config --global init.defaultBranch main
NOW=1796700000; export NOW REPO=o/r PUBLIC=ghcr.example/o/r FIX="$T/fix"
mkdir -p "$T/bin" "$FIX"
cat > "$T/bin/gh" <<'STUB'
#!/usr/bin/env bash
# gh api PATH [--jq EXPR]: the fixture of PATH ($FIX/<path with / ? & = as _>), through jq; none: exit 1
[ "$1" = api ] || exit 2
f="$FIX/$(printf '%s' "$2" | tr '/?&=' '____')"
[ -f "$f" ] || { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }
if [ "${3:-}" = --jq ]; then jq -r "$4" "$f"; else cat "$f"; fi
STUB
cat > "$T/bin/crane" <<'STUB'
#!/usr/bin/env bash
# crane digest REF: the digest of REF in $FIX/crane.txt ("REF DIGEST" lines); none: exit 1
[ "$1" = digest ] || exit 2
awk -v r="$2" '$1 == r {print $2; f=1} END {exit !f}' "$FIX/crane.txt"
STUB
chmod +x "$T/bin/gh" "$T/bin/crane"; export PATH="$T/bin:$PATH"
fx() { printf '%s' "$2" > "$FIX/$(printf '%s' "$1" | tr '/?&=' '____')"; }   # API_PATH JSON
iso() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; }

# the remote: 16 published, 17 reserved 2 h ago, 19 abandoned, 20 withdrawn
git init -q --bare "$T/remote.git"; git init -q "$T/src"; cd "$T/src"
git commit -q --allow-empty -m base; git push -q "$T/remote.git" main
D16="sha256:$(printf '6%.0s' {1..64})"
reserve() { # N AGE_HOURS
  GIT_COMMITTER_DATE="@$((NOW - $2 * 3600)) +0000" git tag -a "xbp-rev/$1" \
    -m "{\"controller_version\": \"v1.15.19\", \"index_digest\": \"sha256:$(head -c 64 /dev/zero | tr '\0' "${1: -1}")\"}"
  git push -q "$T/remote.git" "refs/tags/xbp-rev/$1"
}
reserve 16 48; git tag -m pub controller-v1.15.19-xbp.16; git push -q "$T/remote.git" refs/tags/controller-v1.15.19-xbp.16
reserve 17 2; reserve 19 30; git tag -m gone xbp-abandoned/19; reserve 20 40
git tag -m pub controller-v1.15.19-xbp.20; git tag -m bad xbp-withdrawn/20; git push -q "$T/remote.git" --tags
echo "$PUBLIC/controller:v1.15.19-xbp.16 $D16" > "$FIX/crane.txt"

good() {
  for wf in cve-check.yml nightly.yml; do
    fx "repos/o/r/actions/workflows/$wf" '{"state": "active"}'
    fx "repos/o/r/actions/workflows/$wf/runs?event=schedule&status=success&per_page=1" \
      "{\"workflow_runs\": [{\"created_at\": \"$(iso $((NOW - 5 * 3600)))\"}]}"
  done
  rm -f "$FIX/repos_o_r_actions_workflows_os-refresh.yml"
  fx "repos/o/r/issues?state=open&per_page=100" '[
    {"number": 3, "title": "CI: nightly failed", "labels": [{"name": "acknowledged"}]},
    {"number": 4, "title": "CI: fix the nightly", "labels": [], "pull_request": {}},
    {"number": 5, "title": "an ordinary issue", "labels": []}]'
}
pass=0; fail=0
case_() { # NAME expect-ok|expect-fail [MISS_TEXT]
  local rc=0
  "$HERE/watchdog.sh" "$T/remote.git" > "$T/out" 2>&1 || rc=$?
  if { [ "$2" = expect-ok ] && [ "$rc" = 0 ]; } ||
     { [ "$2" = expect-fail ] && [ "$rc" = 1 ] && grep -q "^MISS: .*$3" "$T/out"; }; then
    pass=$((pass + 1)); echo "ok    $1"
  else
    fail=$((fail + 1)); echo "FAIL  $1 (exit $rc)"; sed 's/^/        /' "$T/out"
  fi
}

good; case_ "everything in order" expect-ok
good; fx "repos/o/r/actions/workflows/nightly.yml/runs?event=schedule&status=success&per_page=1" \
  "{\"workflow_runs\": [{\"created_at\": \"$(iso $((NOW - 30 * 3600)))\"}]}"
case_ "a nightly success 30 h old" expect-fail "nightly.yml: last scheduled success 30 h ago"
good; fx "repos/o/r/actions/workflows/cve-check.yml" '{"state": "disabled_inactivity"}'
case_ "a disabled cve-check" expect-fail "cve-check.yml is disabled_inactivity"
good; fx "repos/o/r/actions/workflows/os-refresh.yml" '{"state": "active"}'
fx "repos/o/r/actions/workflows/os-refresh.yml/runs?event=schedule&status=success&per_page=1" '{"workflow_runs": []}'
case_ "os-refresh, once there, without a successful run" expect-fail "os-refresh.yml: no successful scheduled run"
good; reserve 18 10
case_ "a reservation 10 h old, neither published nor abandoned" expect-fail "release 18: reserved 10 h ago"
git tag -m gone xbp-abandoned/18; git push -q "$T/remote.git" refs/tags/xbp-abandoned/18
good; echo "$PUBLIC/controller:v1.15.19-xbp.16 sha256:$(printf '0%.0s' {1..64})" > "$FIX/crane.txt"
case_ "a published release whose public tag is another digest" expect-fail "release 16: its release tag exists"
echo "$PUBLIC/controller:v1.15.19-xbp.16 $D16" > "$FIX/crane.txt"
good; fx "repos/o/r/issues?state=open&per_page=100" '[{"number": 7, "title": "Updates or vulnerabilities to assess", "labels": []}]'
case_ "an unacknowledged tracking issue" expect-fail "#7 Updates or vulnerabilities to assess: open, not acknowledged"
good; case_ "in order again once 18 is abandoned" expect-ok

echo "$pass of $((pass + fail)) cases pass"
[ "$fail" = 0 ]
