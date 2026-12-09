#!/usr/bin/env bash
# Failure alerting (every scheduled and release workflow ends with a job that runs this on a failure or a
# cancellation): opens the tracking issue "CI: <workflow> failed", or comments on it when one is open, with
# the run's link. One open issue per workflow, so repeated failures do not pile up. Close the issue once the
# cause is fixed; the daily watchdog (the private ghcr.io pipeline) alerts on every open tracking issue that
# does not carry the label `acknowledged`.
#
#   GH_TOKEN=… distribution/ci/track-failure.sh          in a workflow job with `issues: write`
#   DRY_RUN=1 distribution/ci/track-failure.sh            print what it would do (reads the issues only)
#
# GITHUB_REPOSITORY, GITHUB_WORKFLOW, GITHUB_RUN_ID (and GITHUB_RUN_ATTEMPT, GITHUB_EVENT_NAME, GITHUB_SHA,
# GITHUB_REF_NAME, GITHUB_SERVER_URL) come from the Actions environment.
set -euo pipefail
die() { echo "ERROR: $*" >&2; exit 1; }
: "${GITHUB_REPOSITORY:?}" "${GITHUB_WORKFLOW:?}" "${GITHUB_RUN_ID:?}"
command -v gh >/dev/null || die "missing tool: gh"
repo="$GITHUB_REPOSITORY"
url="${GITHUB_SERVER_URL:-https://github.com}/$repo/actions/runs/$GITHUB_RUN_ID"
[ -z "${GITHUB_RUN_ATTEMPT:-}" ] || [ "$GITHUB_RUN_ATTEMPT" = 1 ] || url="$url/attempts/$GITHUB_RUN_ATTEMPT"
title="CI: $GITHUB_WORKFLOW failed"
line="$(date -u +%Y-%m-%dT%H:%MZ): [run $GITHUB_RUN_ID]($url) (${GITHUB_EVENT_NAME:-?} on ${GITHUB_REF_NAME:-?}, commit ${GITHUB_SHA:0:9}) failed or was cancelled."

# exact title among the open issues (the search is fuzzy)
number="$(gh issue list -R "$repo" --state open --search "\"$title\" in:title" --limit 50 --json number,title \
  --jq "[.[] | select(.title == \"$title\") | .number] | min // empty")"
if [ -n "$number" ]; then
  echo "tracking issue #$number is open: adding this run"
  [ "${DRY_RUN:-0}" = 1 ] && { echo "would comment: $line"; exit 0; }
  gh issue comment "$number" -R "$repo" --body "$line"
else
  body="$line

The workflow's last job opened this issue (distribution/ci/track-failure.sh); later failures of \`$GITHUB_WORKFLOW\` are added here while it is open. Close it once the cause is fixed. The daily watchdog alerts while it is open without the label \`acknowledged\`."
  echo "no open tracking issue: opening \"$title\""
  [ "${DRY_RUN:-0}" = 1 ] && { printf 'would open, body:\n%s\n' "$body"; exit 0; }
  gh issue create -R "$repo" --title "$title" --body "$body"
fi
