#!/usr/bin/env bash
# The tracking issue of the daily update and vulnerability check (cve-check.yml): "Updates or vulnerabilities
# to assess". FINDINGS is distribution/ci/cve-check.sh's Markdown (empty: no findings).
# - findings, no open issue: open one with them;
# - findings that differ from the open issue's: replace its list, comment what was added and removed, and,
#   when one is new, drop the label `acknowledged`, so that the watchdog (the private ghcr.io pipeline) alerts on
#   the new ones (findings that are only gone, fixed or dismissed, leave nothing new to assess: the label stays);
# - the same findings: nothing (no daily comment), or only the list replaced when it reads differently (a
#   branch at another commit, two branches now at one commit).
# A finding is the pair of a section's name and a line in it: a maintained line (the heading's branches, each
# its own, without the commit), a published image (its tag, without the digest), the release numbers or code
# scanning; so a branch catching up with another changes nothing, a finding on one more branch or image does.
# A published image's source findings count without their "source <commit>: " (a new build of a version, the
# same finding). The body is read without carriage returns (an edit in the web UI saves CRLF).
# - no findings and an open issue: comment and close it.
#
#   GH_TOKEN=… distribution/ci/track-findings.sh FINDINGS     in a job with `issues: write`
#   DRY_RUN=1 distribution/ci/track-findings.sh FINDINGS      print what it would do (reads the issues only)
set -euo pipefail
export LC_ALL=C   # sort and comm in one byte order, whatever the caller's locale
die() { echo "ERROR: $*" >&2; exit 1; }
F="${1:?usage: track-findings.sh FINDINGS}"; [ -f "$F" ] || die "no file $F"
: "${GITHUB_REPOSITORY:?}" "${GITHUB_RUN_ID:?}"
command -v gh >/dev/null || die "missing tool: gh"
repo="$GITHUB_REPOSITORY"
url="${GITHUB_SERVER_URL:-https://github.com}/$repo/actions/runs/$GITHUB_RUN_ID"
title="Updates or vulnerabilities to assess"
dry() { [ "${DRY_RUN:-0}" = 1 ]; }
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT

number="$(gh issue list -R "$repo" --state open --search "\"$title\" in:title" --limit 50 --json number,title \
  --jq "[.[] | select(.title == \"$title\") | .number] | min // empty")"
findings="$(cat "$F")"
body() {
  printf '%s\n\n<!-- findings -->\n%s\n<!-- /findings -->\n\n%s\n' \
    "The daily check (distribution/ci/cve-check.sh) found the following on the maintained lines, their published images and in code scanning (updated by [run $GITHUB_RUN_ID]($url)). Assess each: update the pin (through the usual pull request), fix a code-scanning alert or dismiss it with its reason in the Security tab, or decide it does not apply. The daily check keeps this list current and closes the issue when nothing is left; the watchdog alerts while it is open without the label \`acknowledged\`." \
    "$findings" "Opened and updated by \`cve-check.yml\` (distribution/ci/track-findings.sh)."
}

if [ -z "$findings" ]; then
  if [ -z "$number" ]; then echo "no findings, no open issue"; exit 0; fi
  echo "no findings: closing #$number"
  dry && exit 0
  gh issue close "$number" -R "$repo" --comment "No findings any more ([run $GITHUB_RUN_ID]($url))."
  exit 0
fi

if [ -z "$number" ]; then
  echo "findings, no open issue: opening \"$title\""
  dry && { body; exit 0; }
  body > "$T/body"
  gh issue create -R "$repo" --title "$title" --body-file "$T/body"
  exit 0
fi

pairs() { # findings Markdown -> "section<TAB>finding", sorted, each once
  awk '
    BEGIN { n = 1; names[1] = "" }
    /^### / { h = substr($0, 5); sub(/ \(.*\)$/, "", h); n = split(h, names, ", "); next }
    /^- / { f = substr($0, 3); sub(/^source [0-9a-f]+: /, "", f); for (i = 1; i <= n; i++) print names[i] "\t" f }
  ' | sort -u
}
show() { awk -F'\t' '{ print "- " ($1 == "" ? "" : $1 ": ") $2 }'; }
gh issue view "$number" -R "$repo" --json body,labels > "$T/issue.json"
jq -r .body "$T/issue.json" | tr -d '\r' | sed -n '/^<!-- findings -->$/,/^<!-- \/findings -->$/p' | sed '1d;$d' > "$T/list"
pairs < "$T/list" > "$T/old"
pairs < "$F" > "$T/new"
if cmp -s "$T/old" "$T/new"; then
  if [ "$(cat "$T/list")" = "$findings" ]; then echo "#$number lists the same findings: nothing to do"; exit 0; fi
  echo "#$number lists the same findings, under other headings: replacing its list (no comment, label kept)"
  dry && exit 0
  body > "$T/body"
  gh issue edit "$number" -R "$repo" --body-file "$T/body"
  exit 0
fi
{
  echo "The findings changed ([run $GITHUB_RUN_ID]($url))."
  if comm -13 "$T/old" "$T/new" | grep -q .; then printf '\nNew:\n'; comm -13 "$T/old" "$T/new" | show; fi
  if comm -23 "$T/old" "$T/new" | grep -q .; then printf '\nGone:\n'; comm -23 "$T/old" "$T/new" | show; fi
} > "$T/comment"
new="$(comm -13 "$T/old" "$T/new")"
echo "#$number: findings changed$([ -n "$new" ] || echo " (only gone: the label stays)")"; cat "$T/comment"
dry && exit 0
body > "$T/body"
gh issue edit "$number" -R "$repo" --body-file "$T/body"
gh issue comment "$number" -R "$repo" --body-file "$T/comment"
if [ -n "$new" ] && jq -e '.labels | any(.name == "acknowledged")' "$T/issue.json" >/dev/null; then
  gh issue edit "$number" -R "$repo" --remove-label acknowledged
fi
