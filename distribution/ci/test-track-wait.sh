#!/usr/bin/env bash
# Tests of the refresh wait's tracking (track-wait.sh) against a stub gh (the open issues from a fixture, every
# write recorded):
#   - nothing waits and no issue is open: no write; nothing waits and the wait issue is open: it is closed;
#   - a wait without an issue opens "os-refresh: a refresh waits for arm64";
#   - a wait whose issue is 2 days old adds a comment only; one whose issue is 7 days old renames it to the
#     watchdog's "CI: os-refresh: a refresh has waited more than a week" and comments; the renamed issue only
#     gets comments; an unrelated "CI: os-refresh failed" issue is never touched;
#   - DRY_RUN writes nothing; a decision without `waiting` fails.
#
#   distribution/ci/test-track-wait.sh
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
NOW=1796700000; export NOW GITHUB_REPOSITORY=o/r GITHUB_RUN_ID=42 FIX="$T/fix"
mkdir -p "$T/bin" "$FIX"
cat > "$T/bin/gh" <<'STUB'
#!/usr/bin/env bash
# gh issue list ...: $FIX/open.json; gh issue create|comment|edit|close ...: recorded in $FIX/writes
[ "$1" = issue ] || exit 2
case "$2" in
  list) cat "$FIX/open.json" ;;
  create|comment|edit|close) printf '%s\n' "${*:2}" >> "$FIX/writes" ;;
  *) exit 2 ;;
esac
STUB
chmod +x "$T/bin/gh"; export PATH="$T/bin:$PATH"
iso() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; }
decision() { # WAITING_JSON_ARRAY
  jq -n --argjson w "$1" '{refresh: false, waiting: $w,
    reason: (if ($w | length) > 0 then "amd64 has a package update; arm64 has nothing to refresh against its original build" else "nothing new" end)}' > "$T/decision.json"
}
issues() { # JSON array of {number, title, createdAt}
  printf '%s' "$1" > "$FIX/open.json"; rm -f "$FIX/writes"
}
FAILED='{"number": 3, "title": "CI: os-refresh failed", "createdAt": "'"$(iso $((NOW - 30 * 86400)))"'"}'
pass=0; fail=0
check() { # NAME EXPECTED_EXIT JQ_LIKE_GREP_OF_WRITES|- [ENV...]: the writes (one per line) must match, "-": none
  local name="$1" want="$2" pat="$3" rc=0; shift 3
  env "$@" "$HERE/track-wait.sh" "$T/decision.json" > "$T/out" 2>&1 || rc=$?
  local writes; writes="$(cat "$FIX/writes" 2>/dev/null || true)"
  if [ "$rc" = "$want" ] && { { [ "$pat" = - ] && [ -z "$writes" ]; } || { [ "$pat" != - ] && grep -qE "$pat" <<<"$writes"; }; } &&
     ! grep -qE '^(comment|edit|close) 3 ' <<<"$writes"; then
    pass=$((pass + 1)); echo "ok    $name"
  else
    fail=$((fail + 1)); echo "FAIL  $name (exit $rc)"; sed 's/^/        /' "$T/out"; sed 's/^/        write: /' <<<"$writes"
  fi
}

decision '[]'; issues "[$FAILED]"
check "nothing waits, no wait issue: no write" 0 -
issues "[$FAILED, {\"number\": 7, \"title\": \"os-refresh: a refresh waits for arm64\", \"createdAt\": \"$(iso $((NOW - 3 * 86400)))\"}]"
check "nothing waits any more: the wait issue is closed" 0 '^close 7 -R o/r --comment No longer waiting'
decision '["arm64"]'; issues "[$FAILED]"
check "a new wait opens the wait issue" 0 '^create -R o/r --title os-refresh: a refresh waits for arm64 --body .*runs/42'
issues "[$FAILED, {\"number\": 7, \"title\": \"os-refresh: a refresh waits for arm64\", \"createdAt\": \"$(iso $((NOW - 2 * 86400)))\"}]"
check "a wait 2 days old: a comment, no rename" 0 '^comment 7 -R o/r --body Still waiting for arm64\.'
grep -q '^edit' "$FIX/writes" && { fail=$((fail + 1)); echo "FAIL  a wait 2 days old was renamed"; }
issues "[$FAILED, {\"number\": 7, \"title\": \"os-refresh: a refresh waits for arm64\", \"createdAt\": \"$(iso $((NOW - 7 * 86400)))\"}]"
check "a wait 7 days old: renamed for the watchdog" 0 '^edit 7 -R o/r --title CI: os-refresh: a refresh has waited more than a week$'
check "a wait 7 days old: the comment says the watchdog alerts" 0 '^comment 7 -R o/r --body Still waiting for arm64 since .* \(7 days\); the daily watchdog alerts'
issues "[$FAILED, {\"number\": 7, \"title\": \"CI: os-refresh: a refresh has waited more than a week\", \"createdAt\": \"$(iso $((NOW - 14 * 86400)))\"}]"
check "the renamed issue: comments only" 0 '^comment 7 -R o/r --body Still waiting for arm64\.'
grep -q '^edit' "$FIX/writes" && { fail=$((fail + 1)); echo "FAIL  the renamed issue was renamed again"; }
issues "[$FAILED, {\"number\": 7, \"title\": \"os-refresh: a refresh waits for arm64\", \"createdAt\": \"$(iso $((NOW - 7 * 86400)))\"}]"
check "DRY_RUN writes nothing" 0 - DRY_RUN=1
grep -q 'would run: gh issue edit 7' "$T/out" || { fail=$((fail + 1)); echo "FAIL  DRY_RUN does not say what it would do"; }
echo '{"refresh": false, "reason": "x"}' > "$T/decision.json"; issues "[]"
check "a decision without waiting fails" 1 -

echo "$pass of $((pass + fail)) cases pass"
[ "$fail" = 0 ]
