#!/usr/bin/env bash
# The tracking issue of the daily update and vulnerability check (cve-check.yml): "Updates or vulnerabilities
# to assess". FINDINGS is distribution/ci/cve-check.sh's Markdown (empty: no findings).
# - findings, no open issue: open one with them;
# - findings that differ from the open issue's: replace its list, comment what was added and removed, and,
#   when one is new, drop the label `acknowledged`, so that the watchdog (the private ghcr.io pipeline) alerts on
#   the new ones (findings that are only gone, fixed or dismissed, leave nothing new to assess: the label stays);
# - the same findings: nothing (no daily comment), or only the list replaced when it reads differently (a
#   branch at another commit, two branches now at one commit); code-scanning alerts under new numbers: the
#   list replaced and a comment naming them, the label kept.
# A finding is the pair of a section's name and a line in it: a maintained line (the heading's branches, each
# its own, without the commit), a published image (its tag, without the digest), the release numbers or code
# scanning; so a branch catching up with another changes nothing, a finding on one more branch or image does.
# A published image's source findings count without their "source <commit>: " (a new build of a version, the
# same finding). A code-scanning alert counts as the kth alert of its rule in its file, by alert number, not as
# that number: an edit of the file can close an alert and open the same one under a new number (zizmor's), and
# that is nothing new to assess, while one more alert of a rule in a file is. A new alert that replaced a fixed
# one of the same rule in the same file reads the same as a renumbering, so the comment names both numbers for a
# person to look at; when one of several alerts of a rule in a file goes, the comment names the kth by number,
# not necessarily the one that went. The body is read without carriage returns (an edit in the web UI saves CRLF).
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
ids() { # pairs -> "section<TAB>finding without its alert number<TAB>k<TAB>pair's finding", k counting the pairs
  # of one section and finding, code-scanning alerts in the order of their numbers (a new alert has a higher one)
  awk -F'\t' '{ f = $2; n = 0
      if ($1 == "Code scanning" && match(f, /^\[#[0-9]+\]\([^)]*\) /)) { n = substr(f, 3, index(f, "]") - 3); f = substr(f, RLENGTH + 1) }
      print $1 "\t" f "\t" n "\t" $2 }' | sort -t "$(printf '\t')" -k1,2 -k3,3n |
    awk -F'\t' '{ k = $1 "\t" $2; print k "\t" (++c[k]) "\t" $4 }'
}
show() { awk -F'\t' '{ print "- " ($1 == "" ? "" : $1 ": ") $2 }'; }
pick() { # KEYS IDS: the pairs of IDS whose first three fields are one of KEYS
  awk -F'\t' 'NR == FNR { k[$0]; next } ($1 FS $2 FS $3) in k { print $1 "\t" $4 }' "$1" "$2"
}
gh issue view "$number" -R "$repo" --json body,labels > "$T/issue.json"
jq -r .body "$T/issue.json" | tr -d '\r' | sed -n '/^<!-- findings -->$/,/^<!-- \/findings -->$/p' | sed '1d;$d' > "$T/list"
pairs < "$T/list" | ids > "$T/old"
pairs < "$F" | ids > "$T/new"
cut -f1-3 "$T/old" | sort > "$T/old.k"
cut -f1-3 "$T/new" | sort > "$T/new.k"
comm -13 "$T/old.k" "$T/new.k" > "$T/added"
comm -23 "$T/old.k" "$T/new.k" > "$T/removed"
# code-scanning alerts under new numbers: their lines changed, their keys did not (those that are new or gone
# are named as such)
cut -f1,4 "$T/old" | sort > "$T/old.p"
cut -f1,4 "$T/new" | sort > "$T/new.p"
pick "$T/added" "$T/new" | sort > "$T/new.shown"
pick "$T/removed" "$T/old" | sort > "$T/gone.shown"
comm -13 "$T/old.p" "$T/new.p" | awk -F'\t' '$1 == "Code scanning"' | sort | comm -23 - "$T/new.shown" > "$T/now"
comm -23 "$T/old.p" "$T/new.p" | awk -F'\t' '$1 == "Code scanning"' | sort | comm -23 - "$T/gone.shown" > "$T/before"
renumbered() {
  echo "Code-scanning alerts under new numbers, of the same rules in the same files (an edit of a file closes its alerts and opens them again; a new alert that replaced a fixed one of the same rule in the same file reads the same, so look at them):"
  printf '\nNow:\n'; show < "$T/now"
  printf '\nBefore:\n'; show < "$T/before"
}
if [ ! -s "$T/added" ] && [ ! -s "$T/removed" ]; then
  if [ "$(cat "$T/list")" = "$findings" ]; then echo "#$number lists the same findings: nothing to do"; exit 0; fi
  if [ ! -s "$T/now" ]; then
    echo "#$number lists the same findings, under other headings: replacing its list (no comment, label kept)"
    dry && exit 0
    body > "$T/body"
    gh issue edit "$number" -R "$repo" --body-file "$T/body"
    exit 0
  fi
  { echo "The same findings ([run $GITHUB_RUN_ID]($url)); the label stays."; echo; renumbered; } > "$T/comment"
  echo "#$number: code-scanning alerts under new numbers: replacing its list, commenting (label kept)"; cat "$T/comment"
  dry && exit 0
  body > "$T/body"
  gh issue edit "$number" -R "$repo" --body-file "$T/body"
  gh issue comment "$number" -R "$repo" --body-file "$T/comment"
  exit 0
fi
{
  echo "The findings changed ([run $GITHUB_RUN_ID]($url))."
  if [ -s "$T/added" ]; then printf '\nNew:\n'; show < "$T/new.shown"; fi
  if [ -s "$T/removed" ]; then printf '\nGone:\n'; show < "$T/gone.shown"; fi
  if [ -s "$T/now" ]; then echo; renumbered; fi
} > "$T/comment"
new="$(cat "$T/added")"
echo "#$number: findings changed$([ -n "$new" ] || echo " (only gone: the label stays)")"; cat "$T/comment"
dry && exit 0
body > "$T/body"
gh issue edit "$number" -R "$repo" --body-file "$T/body"
gh issue comment "$number" -R "$repo" --body-file "$T/comment"
if [ -n "$new" ] && jq -e '.labels | any(.name == "acknowledged")' "$T/issue.json" >/dev/null; then
  gh issue edit "$number" -R "$repo" --remove-label acknowledged
fi
