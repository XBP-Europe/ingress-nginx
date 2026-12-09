#!/usr/bin/env bash
# The weekly refresh's wait, tracked (os-refresh.yml, after decide.sh): a package update on some architectures
# only waits until every architecture can be refreshed. The first run that waits opens the issue
# "os-refresh: a refresh waits for <architectures>"; a run that still waits when that issue is 6 days old or
# more (the next weekly run) renames it "CI: os-refresh: a refresh has waited more than a week", which the daily
# watchdog alerts on until it carries the label `acknowledged` or is closed; a run that no longer waits (a
# refresh started, or nothing is pending any more) closes it. Every run that waits adds a comment.
#
#   GH_TOKEN=… distribution/ci/track-wait.sh DECISION     in a workflow job with `issues: write`
#   DRY_RUN=1 distribution/ci/track-wait.sh DECISION       print what it would do (reads the issues only)
#
# DECISION: decide.sh's JSON. GITHUB_REPOSITORY, GITHUB_RUN_ID (and GITHUB_SERVER_URL) come from the Actions
# environment; NOW (epoch seconds) for the tests.
set -euo pipefail
die() { echo "ERROR: $*" >&2; exit 1; }
[ $# = 1 ] || die "usage: track-wait.sh DECISION"
: "${GITHUB_REPOSITORY:?}" "${GITHUB_RUN_ID:?}"
for t in gh jq; do command -v "$t" >/dev/null || die "missing tool: $t"; done
jq -e '(.waiting | type) == "array" and (.reason | type) == "string"' "$1" >/dev/null 2>&1 ||
  die "$1 is not a decision of decide.sh (waiting, reason)"
repo="$GITHUB_REPOSITORY"; NOW="${NOW:-$(date +%s)}"
url="${GITHUB_SERVER_URL:-https://github.com}/$repo/actions/runs/$GITHUB_RUN_ID"
WAITS="os-refresh: a refresh waits for"
LATE="CI: os-refresh: a refresh has waited more than a week"
waiting="$(jq -r '.waiting | join(", ")' "$1")"
line="$(date -u -d "@$NOW" +%Y-%m-%dT%H:%MZ): [run $GITHUB_RUN_ID]($url): $(jq -r .reason "$1")"
write() { if [ "${DRY_RUN:-0}" = 1 ]; then echo "would run: gh $*"; else gh "$@" >/dev/null; fi; }

# the open wait issue, either title (the search is fuzzy)
open="$(gh issue list -R "$repo" --state open --search "os-refresh in:title" --limit 50 --json number,title,createdAt)"
issue="$(jq -c --arg w "$WAITS " --arg l "$LATE" \
  '[.[] | select((.title | startswith($w)) or .title == $l)] | min_by(.number) // empty' <<<"$open")"

if [ -z "$waiting" ]; then
  if [ -n "$issue" ]; then
    n="$(jq -r .number <<<"$issue")"; echo "no longer waiting: closing #$n"
    write issue close "$n" -R "$repo" --comment "No longer waiting.

$line"
  else
    echo "nothing waits"
  fi
  exit 0
fi

if [ -z "$issue" ]; then
  echo "waiting for $waiting: opening \"$WAITS $waiting\""
  write issue create -R "$repo" --title "$WAITS $waiting" --body "$line

A package update on some architectures only waits until every architecture can be refreshed (distribution/refresh/decide.sh). This issue (distribution/ci/track-wait.sh) records the wait; if the next weekly run still waits, it is renamed \"$LATE\" and the daily watchdog alerts on it. A run that no longer waits closes it."
  exit 0
fi
n="$(jq -r .number <<<"$issue")"; title="$(jq -r .title <<<"$issue")"; since="$(jq -r .createdAt <<<"$issue")"
days=$(( (NOW - $(date -d "$since" +%s)) / 86400 ))
if [ "$title" != "$LATE" ] && [ "$days" -ge 6 ]; then
  echo "#$n: waiting since $since ($days days): renaming it \"$LATE\""
  write issue edit "$n" -R "$repo" --title "$LATE"
  write issue comment "$n" -R "$repo" --body "Still waiting for $waiting since $since ($days days); the daily watchdog alerts on this issue until it carries the label \`acknowledged\` or is closed.

$line"
else
  echo "#$n: still waiting for $waiting ($days days)"
  write issue comment "$n" -R "$repo" --body "Still waiting for $waiting.

$line"
fi
