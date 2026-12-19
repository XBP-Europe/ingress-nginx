#!/usr/bin/env bash
# The watchdog (plan §8): GitHub sends our team no email of its own, so the private ghcr.io pipeline runs this
# every day, from a pinned commit of this repository, and fails (which emails the team) when anything is amiss:
#   - the scheduled workflows succeeded recently: cve-check.yml and nightly.yml within 26 h, os-refresh.yml
#     within 8 days (a workflow added less than that ago passes before its first scheduled run); none of them
#     is disabled (GitHub disables scheduled workflows after 60 days without repository activity);
#   - every release reservation xbp-rev/<N> older than 6 h ended: published (its release tag exists and the
#     public controller tag v<version>-xbp.<N> is the record's digest), abandoned or withdrawn;
#   - no tracking issue ("CI: <workflow> failed", "Updates or vulnerabilities to assess") is open without the
#     label acknowledged.
#   - no workflow run of the last 26 h failed to start (startup_failure: it runs no job, its track-failure job
#     neither, so no issue opens);
#   - the newest release is at most 40 days old (the weekly OS refresh publishes when Alpine's packages or DB-IP's
#     monthly database changed: older means that path published nothing while it should have).
# The GitHub API through curl (the pipeline's agent has no gh). An answer that cannot be read (no network, a
# refused token, any status but 200, a 404 where the thing must exist) is a MISS, never a pass.
#
#   distribution/ci/watchdog.sh [REMOTE]     REMOTE: the repository's git remote or URL      [origin]
#
# GH_TOKEN: read access (actions, issues), given to curl on its standard input, never on its command line.
# REPO: owner/name [XBP-Europe/ingress-nginx]; PUBLIC: the image packages [ghcr.io/xbp-europe/ingress-nginx];
# GITHUB_API [https://api.github.com]; NOW: the time (epoch seconds) for the tests. Needs curl, git, jq, crane.
# Prints one line per check; exit 0 when all hold, 1 when one does not.
set -euo pipefail
REMOTE="${1:-origin}"
REPO="${REPO:-XBP-Europe/ingress-nginx}"; PUBLIC="${PUBLIC:-ghcr.io/xbp-europe/ingress-nginx}"
API="${GITHUB_API:-https://api.github.com}"
NOW="${NOW:-$(date +%s)}"
miss=0
ok() { echo "ok:   $*"; }
bad() { echo "MISS: $*"; miss=1; }
epoch() { date -d "$1" +%s; }
for t in curl git jq crane; do command -v "$t" >/dev/null || { echo "MISS: $t is not installed"; exit 1; }; done
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT

# api PATH: GitHub's answer for PATH on stdout; exit 0 (HTTP 200), 4 (404), 1 (anything else, said on stderr)
api() {
  local code
  code="$({ [ -z "${GH_TOKEN:-}" ] || printf 'header = "Authorization: Bearer %s"\n' "$GH_TOKEN"; } |
    curl -sS --retry 3 -K - -o "$T/answer" -w '%{http_code}' -H 'Accept: application/vnd.github+json' \
      -H 'X-GitHub-Api-Version: 2022-11-28' "$API/$1")" || { echo "GitHub API $1: no answer" >&2; return 1; }
  case "$code" in
    200) cat "$T/answer" ;;
    404) return 4 ;;
    *) echo "GitHub API $1: HTTP $code $(jq -r '.message? // empty' "$T/answer" 2>/dev/null || true)" >&2; return 1 ;;
  esac
}

# ------------------------------------------------------------------ scheduled workflows
for spec in cve-check.yml:26 nightly.yml:26 os-refresh.yml:192; do
  wf="${spec%%:*}"; hours="${spec#*:}"; rc=0
  w="$(api "repos/$REPO/actions/workflows/$wf")" || rc=$?
  if [ "$rc" = 4 ]; then bad "$wf: not found"; continue; fi
  if [ "$rc" != 0 ]; then bad "$wf: its state cannot be read"; continue; fi
  state="$(jq -r .state <<<"$w")"
  [ "$state" = active ] || { bad "$wf is $state (GitHub disables scheduled workflows after 60 days without activity)"; continue; }
  rc=0; runs="$(api "repos/$REPO/actions/workflows/$wf/runs?event=schedule&status=success&per_page=1")" || rc=$?
  if [ "$rc" != 0 ]; then bad "$wf: its runs cannot be read"; continue; fi
  last="$(jq -r '.workflow_runs[0].created_at // empty' <<<"$runs")"
  if [ -z "$last" ]; then
    added="$(jq -r '.created_at // empty' <<<"$w")"
    if [ -n "$added" ] && [ $(( (NOW - $(epoch "$added")) / 3600 )) -lt "$hours" ]; then
      ok "$wf: added $(( (NOW - $(epoch "$added")) / 3600 )) h ago ($added), its first scheduled run not due yet"
    else bad "$wf: no successful scheduled run"; fi
    continue
  fi
  age=$(( (NOW - $(epoch "$last")) / 3600 ))
  if [ "$age" -le "$hours" ]; then ok "$wf: last scheduled success $age h ago ($last)"
  else bad "$wf: last scheduled success $age h ago ($last), more than $hours h"; fi
done

# ------------------------------------------------------------------ release reservations
tags="$(git ls-remote --tags --refs "$REMOTE" 2>/dev/null | sed 's#.*refs/tags/##')" || { bad "cannot list the tags of $REMOTE"; tags=""; }
git init -q "$T/r"
for n in $(sed -n 's#^xbp-rev/\([0-9]\{1,\}\)$#\1#p' <<<"$tags" | sort -n); do
  if grep -qx "xbp-withdrawn/$n" <<<"$tags"; then ok "release $n: withdrawn"; continue; fi
  if grep -qx "xbp-abandoned/$n" <<<"$tags"; then ok "release $n: abandoned"; continue; fi
  git -C "$T/r" fetch -q --no-tags "$REMOTE" "+refs/tags/xbp-rev/$n:refs/rev/$n" || { bad "release $n: cannot fetch xbp-rev/$n"; continue; }
  reserved="$(git -C "$T/r" for-each-ref --format='%(taggerdate:unix)' "refs/rev/$n")"
  record="$(git -C "$T/r" for-each-ref --format='%(contents)' "refs/rev/$n")"
  v="$(jq -r '.controller_version // empty' <<<"$record" 2>/dev/null || true)"
  index="$(jq -r '.index_digest // empty' <<<"$record" 2>/dev/null || true)"
  if grep -qE "^controller-v[0-9.]+-xbp\.$n\$" <<<"$tags"; then
    if [ -z "$v" ] || [ -z "$index" ]; then bad "release $n: published, but its record has no version or digest"; continue; fi
    if [ "$(crane digest "$PUBLIC/controller:$v-xbp.$n" 2>/dev/null || true)" = "$index" ]; then
      ok "release $n: published ($PUBLIC/controller:$v-xbp.$n@$index)"
    else
      bad "release $n: its release tag exists, but $PUBLIC/controller:$v-xbp.$n is not the record's $index"
    fi
    continue
  fi
  age=$(( (NOW - ${reserved:-0}) / 3600 ))
  if [ "$age" -lt 6 ]; then ok "release $n: reserved $age h ago, in progress"
  else bad "release $n: reserved $age h ago and neither published nor abandoned (finish it: release.yml with revision $n, or revision.sh abandon)"; fi
done
grep -q '^xbp-rev/' <<<"$tags" || ok "no release reservations yet"

# ------------------------------------------------------------------ runs that never started
# A run that fails before its first job (an invalid workflow, a pinned action no longer allowed, a missing reusable
# workflow) runs nothing, its track-failure job included, so no issue opens: a scheduled workflow then shows up only
# as a stale success above, a dispatched one (release.yml) not at all. The runs API cannot filter by this
# conclusion: every run of the last 26 h (a page of 100 at a time, at most 10 pages).
since="$(date -u -d "@$((NOW - 26 * 3600))" +%Y-%m-%dT%H:%M:%SZ)"
failed=""; page=1; readable=1
while :; do
  rc=0; recent="$(api "repos/$REPO/actions/runs?created=%3E%3D$since&per_page=100&page=$page")" || rc=$?
  [ "$rc" = 0 ] || { readable=0; break; }
  failed+="$(jq -r '.workflow_runs[] | select(.conclusion == "startup_failure") | "\(.name) run \(.id) (\(.event), \(.created_at))"' <<<"$recent")"$'\n'
  [ "$(jq '.workflow_runs | length' <<<"$recent")" -ge 100 ] && [ "$page" -lt 10 ] || break
  page=$((page + 1))
done
if [ "$readable" = 0 ]; then bad "the workflow runs of the last 26 h cannot be read"
elif [ -z "${failed//$'\n'/}" ]; then ok "no workflow run failed to start in the last 26 h"
else
  while read -r l; do [ -z "$l" ] || bad "$l never started (startup_failure): no job ran, no failure issue opened"; done <<<"$failed"
fi

# ------------------------------------------------------------------ the newest release
rc=0; latest="$(api "repos/$REPO/releases/latest")" || rc=$?
if [ "$rc" = 4 ]; then ok "no release published yet"
elif [ "$rc" != 0 ]; then bad "the latest release cannot be read"
else
  pub="$(jq -r '.published_at // empty' <<<"$latest")"; rel="$(jq -r '.tag_name // empty' <<<"$latest")"
  if [ -z "$pub" ]; then bad "the latest release $rel has no publication date"
  else
    days=$(( (NOW - $(epoch "$pub")) / 86400 ))
    if [ "$days" -le 40 ]; then ok "newest release $rel published $days days ago"
    else bad "newest release $rel published $days days ago, more than 40: the weekly OS refresh published nothing (os-refresh.yml)"; fi
  fi
fi

# ------------------------------------------------------------------ tracking issues
issues=""
if open="$(api "repos/$REPO/issues?state=open&per_page=100")"; then
  issues="$(jq -r '.[] | select(.pull_request | not) | select((.title | startswith("CI: ")) or .title == "Updates or vulnerabilities to assess") | [.number, .title, ([.labels[].name] | index("acknowledged") != null)] | @tsv' <<<"$open")"
  [ -n "$issues" ] || ok "no open tracking issue"
else
  bad "the open issues cannot be read"
fi
while IFS=$'\t' read -r num title acked; do
  [ -n "$num" ] || continue
  if [ "$acked" = true ]; then ok "#$num $title: acknowledged"
  else bad "#$num $title: open, not acknowledged"; fi
done <<<"$issues"

[ "$miss" = 0 ] || { echo "the watchdog found something amiss: see the MISS lines" >&2; exit 1; }
echo "all checks hold"
