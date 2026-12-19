#!/usr/bin/env bash
# Tests of the watchdog (watchdog.sh, plan §8) against a stub curl (fixture JSON per GitHub API path), a stub
# crane (the public tags' digests) and a throwaway git remote with release reservations:
#   - everything in order: scheduled successes in time, os-refresh added 2 days ago and not run yet, releases
#     published (on the record's digest), abandoned, withdrawn or reserved < 6 h ago, tracking issues
#     acknowledged: exit 0; the token reaches curl on its standard input, not on its command line;
#   - each of these fails: a nightly success 30 h old, a disabled cve-check, a cve-check that is not found,
#     os-refresh added 10 days ago without a successful run, a refused token (HTTP 401) for os-refresh or for
#     the issues, a reservation 10 h old that is neither published nor abandoned, a published release whose
#     public tag is another digest, an unacknowledged tracking issue (also a refresh wait renamed after a
#     week by track-wait.sh, not one in its first week); a pull request named "CI: …" is no tracking issue;
#     a run of the last 26 h that never started (startup_failure), unreadable runs (HTTP 401), a newest release
#     50 days old (none at all is in order).
#
#   distribution/ci/test-watchdog.sh
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
git config --global user.name test; git config --global user.email test@example.invalid
git config --global init.defaultBranch main
NOW=1796700000; export NOW REPO=o/r PUBLIC=ghcr.example/o/r GITHUB_API=https://api.example.invalid FIX="$T/fix"
export GH_TOKEN=test-token-4f1c
mkdir -p "$T/bin" "$FIX"
cat > "$T/bin/curl" <<'STUB'
#!/usr/bin/env bash
# curl ... -K - -o FILE -w '%{http_code}' ... URL: the fixture of URL's API path ($FIX/<path with / ? & = as _>)
# into FILE and 200 as the status; <fixture>.status: that status instead; none: 404. Its standard input (the
# config) is appended to $FIX/stdin, its arguments to $FIX/args.
cat >> "$FIX/stdin"; printf '%s\n' "$*" >> "$FIX/args"
out=""; url=""
while [ $# -gt 0 ]; do case "$1" in -o) out="$2"; shift ;; https://*) url="$1" ;; esac; shift; done
f="$FIX/$(printf '%s' "${url#"$GITHUB_API"/}" | tr '/?&=' '____')"
if [ -f "$f.status" ]; then echo '{"message": "Bad credentials"}' > "$out"; cat "$f.status"
elif [ -f "$f" ]; then cp "$f" "$out"; printf 200
else echo '{"message": "Not Found"}' > "$out"; printf 404; fi
STUB
cat > "$T/bin/crane" <<'STUB'
#!/usr/bin/env bash
# crane digest REF: the digest of REF in $FIX/crane.txt ("REF DIGEST" lines); none: exit 1
[ "$1" = digest ] || exit 2
awk -v r="$2" '$1 == r {print $2; f=1} END {exit !f}' "$FIX/crane.txt"
STUB
chmod +x "$T/bin/curl" "$T/bin/crane"; export PATH="$T/bin:$PATH"
fx() { printf '%s' "$2" > "$FIX/$(printf '%s' "$1" | tr '/?&=' '____')"; }   # API_PATH JSON
status() { printf '%s' "$2" > "$FIX/$(printf '%s' "$1" | tr '/?&=' '____').status"; }   # API_PATH HTTP_STATUS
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
  rm -f "$FIX"/*.status "$FIX/stdin" "$FIX/args"
  for wf in cve-check.yml nightly.yml; do
    fx "repos/o/r/actions/workflows/$wf" '{"state": "active"}'
    fx "repos/o/r/actions/workflows/$wf/runs?event=schedule&status=success&per_page=1" \
      "{\"workflow_runs\": [{\"created_at\": \"$(iso $((NOW - 5 * 3600)))\"}]}"
  done
  fx "repos/o/r/actions/workflows/os-refresh.yml" "{\"state\": \"active\", \"created_at\": \"$(iso $((NOW - 48 * 3600)))\"}"
  fx "repos/o/r/actions/workflows/os-refresh.yml/runs?event=schedule&status=success&per_page=1" '{"workflow_runs": []}'
  fx "repos/o/r/actions/runs?created=%3E%3D$(iso $((NOW - 26 * 3600)))&per_page=100&page=1" \
    "{\"workflow_runs\": [{\"name\": \"nightly\", \"id\": 1, \"event\": \"schedule\", \"conclusion\": \"success\", \"created_at\": \"$(iso $((NOW - 5 * 3600)))\"}]}"
  fx "repos/o/r/releases/latest" "{\"tag_name\": \"controller-v1.15.19-xbp.16\", \"published_at\": \"$(iso $((NOW - 5 * 86400)))\"}"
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
# what curl was given in "everything in order": the token in its config on stdin, nowhere in its arguments
token_on_stdin() { grep -qx "header = \"Authorization: Bearer $GH_TOKEN\"" "$FIX/stdin" && ! grep -q "$GH_TOKEN" "$FIX/args"; }
if token_on_stdin; then pass=$((pass + 1)); echo "ok    the token reaches curl on its standard input only"
else fail=$((fail + 1)); echo "FAIL  the token reaches curl on its standard input only"; fi
good; fx "repos/o/r/actions/workflows/nightly.yml/runs?event=schedule&status=success&per_page=1" \
  "{\"workflow_runs\": [{\"created_at\": \"$(iso $((NOW - 30 * 3600)))\"}]}"
case_ "a nightly success 30 h old" expect-fail "nightly.yml: last scheduled success 30 h ago"
good; fx "repos/o/r/actions/workflows/cve-check.yml" '{"state": "disabled_inactivity"}'
case_ "a disabled cve-check" expect-fail "cve-check.yml is disabled_inactivity"
good; rm "$FIX/repos_o_r_actions_workflows_cve-check.yml"
case_ "a cve-check that is not found" expect-fail "cve-check.yml: not found"
good; fx "repos/o/r/actions/workflows/os-refresh.yml" "{\"state\": \"active\", \"created_at\": \"$(iso $((NOW - 240 * 3600)))\"}"
case_ "os-refresh added 10 days ago without a successful run" expect-fail "os-refresh.yml: no successful scheduled run"
good; status "repos/o/r/actions/workflows/os-refresh.yml" 401
case_ "a refused token for os-refresh (HTTP 401) is no pass" expect-fail "os-refresh.yml: its state cannot be read"
good; status "repos/o/r/issues?state=open&per_page=100" 401
case_ "a refused token for the issues (HTTP 401) is no pass" expect-fail "the open issues cannot be read"
good; reserve 18 10
case_ "a reservation 10 h old, neither published nor abandoned" expect-fail "release 18: reserved 10 h ago"
git tag -m gone xbp-abandoned/18; git push -q "$T/remote.git" refs/tags/xbp-abandoned/18
good; echo "$PUBLIC/controller:v1.15.19-xbp.16 sha256:$(printf '0%.0s' {1..64})" > "$FIX/crane.txt"
case_ "a published release whose public tag is another digest" expect-fail "release 16: its release tag exists"
echo "$PUBLIC/controller:v1.15.19-xbp.16 $D16" > "$FIX/crane.txt"
good; fx "repos/o/r/issues?state=open&per_page=100" '[{"number": 7, "title": "Updates or vulnerabilities to assess", "labels": []}]'
case_ "an unacknowledged tracking issue" expect-fail "#7 Updates or vulnerabilities to assess: open, not acknowledged"
good; fx "repos/o/r/issues?state=open&per_page=100" '[{"number": 8, "title": "os-refresh: a refresh waits for arm64", "labels": []}]'
case_ "a refresh wait in its first week is no alert" expect-ok
good; fx "repos/o/r/issues?state=open&per_page=100" '[{"number": 8, "title": "CI: os-refresh: a refresh has waited more than a week", "labels": []}]'
case_ "a refresh wait renamed after a week (track-wait.sh) is one" expect-fail "#8 CI: os-refresh: a refresh has waited more than a week: open, not acknowledged"
good; case_ "in order again once 18 is abandoned" expect-ok
good; fx "repos/o/r/actions/runs?created=%3E%3D$(iso $((NOW - 26 * 3600)))&per_page=100&page=1" \
  "{\"workflow_runs\": [{\"name\": \"release\", \"id\": 9, \"event\": \"workflow_dispatch\", \"conclusion\": \"startup_failure\", \"created_at\": \"$(iso $((NOW - 3 * 3600)))\"}]}"
case_ "a run that never started (startup_failure)" expect-fail "release run 9 (workflow_dispatch, .*) never started"
good; status "repos/o/r/actions/runs?created=%3E%3D$(iso $((NOW - 26 * 3600)))&per_page=100&page=1" 401
case_ "unreadable workflow runs are no pass" expect-fail "the workflow runs of the last 26 h cannot be read"
good; fx "repos/o/r/releases/latest" "{\"tag_name\": \"controller-v1.15.19-xbp.16\", \"published_at\": \"$(iso $((NOW - 50 * 86400)))\"}"
case_ "a newest release 50 days old" expect-fail "newest release controller-v1.15.19-xbp.16 published 50 days ago, more than 40"
good; rm -f "$FIX/repos_o_r_releases_latest"
case_ "no release yet is in order" expect-ok

echo "$pass of $((pass + fail)) cases pass"
[ "$fail" = 0 ]
