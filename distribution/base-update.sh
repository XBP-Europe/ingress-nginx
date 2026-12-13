#!/usr/bin/env bash
# Landing a new upstream base (a rebase onto a new Chainguard tag, see "Moving to a new Chainguard release" in
# distribution/README.md): the maintained release branch and main move to the candidate update/<base> in one
# atomic --force-with-lease push, under a temporary org-admin bypass of the two branch rulesets ("branches" on
# main, "release branches" on release-v*; both forbid force pushes) that is removed whatever the push does.
# Run by an org owner, after the candidate's push run is green and its range-diff is reviewed.
#   distribution/base-update.sh land CANDIDATE OLD    checks, bypass on, atomic push, bypass off, verify
#   distribution/base-update.sh check CANDIDATE OLD   only the checks (read-only)
#   distribution/base-update.sh bypass-on | bypass-off | show
#   BRANCH=release-v1.15   REMOTE=origin   CLONE=[the clone this script is in]
# land refuses unless: both remote branches are at OLD; every required check of main's ruleset but dco is green
# on the exact CANDIDATE commit (from the push of update/<base>); every commit in controller-v<TAG>..CANDIDATE
# has the public committer (the owner's rebase) and its author's Signed-off-by (dco.yml runs on pull requests
# only); every commit line of the candidate's compat-reviewed that names one of OLD's commits names its counterpart
# (release/compat.py rebase, which also lists our commits the rebase dropped or changed: the base line's note
# covers them).
set -euo pipefail
R=XBP-Europe/ingress-nginx
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLONE="${CLONE:-$(git -C "$HERE" rev-parse --show-toplevel)}"
BRANCH="${BRANCH:-release-v1.15}"; REMOTE="${REMOTE:-origin}"
ID='csteinlxbp <220264240+csteinlxbp@users.noreply.github.com>'
ACTIONS_APP=15368
api() { gh api -H "X-GitHub-Api-Version: 2022-11-28" "$@"; }
die() { echo "ERROR: $*" >&2; exit 1; }
id="$(api "repos/$R/rulesets" --jq '.[] | select(.name == "branches") | .id')"
rid="$(api "repos/$R/rulesets" --jq '.[] | select(.name == "release branches") | .id')"
if [ -z "$id" ] || [ -z "$rid" ]; then die "no rulesets named branches and release branches"; fi
put() {
  local r rc=0
  for r in "$id" "$rid"; do
    api "repos/$R/rulesets/$r" |
      jq "{name, target, enforcement, conditions, bypass_actors: (.bypass_actors // []), rules} | $1" |
      api -X PUT "repos/$R/rulesets/$r" --input - --jq '"ruleset " + .name + ": bypass " + (.bypass_actors | tojson)' ||
      rc=1
  done
  return "$rc"
}
remote_sha() { git -C "$CLONE" ls-remote --exit-code "$REMOTE" "refs/heads/$1" | cut -f1; }

checks() {
  [ $# -eq 2 ] || die "usage: base-update.sh land|check CANDIDATE OLD"
  local base req ctx bad n
  cand="$(git -C "$CLONE" rev-parse --verify "$1^{commit}")" || die "no commit $1"
  old="$(git -C "$CLONE" rev-parse --verify "$2^{commit}")" || die "no commit $2"
  echo "==> candidate $cand, replacing $old on $BRANCH and main"
  for b in "$BRANCH" main; do
    [ "$(remote_sha "$b")" = "$old" ] || die "$REMOTE/$b is not at $old (moved since the review?)"
  done
  base="controller-$(git -C "$CLONE" show "$cand:TAG" | tr -d '[:space:]')"
  git -C "$CLONE" merge-base --is-ancestor "$base" "$cand" || die "$base is not an ancestor of the candidate"
  [ "$(remote_sha "update/${base#controller-}" 2>/dev/null || true)" = "$cand" ] ||
    echo "note: update/${base#controller-} on $REMOTE is not the candidate (checks are looked up by commit)"
  bad="$(git -C "$CLONE" log --format='%h%x09%an <%ae>%x09%cn <%ce>%x09%(trailers:key=Signed-off-by,valueonly,separator=;)' \
    "$base..$cand" | awk -F'\t' -v id="$ID" '$3 != id || index($4, $2) == 0')"
  [ -z "$bad" ] || die "commits without the public committer or their author's sign-off:"$'\n'"$bad"
  echo "  sign-off ok: $(git -C "$CLONE" rev-list --count "$base..$cand") commits in $base..candidate"
  (cd "$CLONE" && "$HERE/release/compat.py" rebase "$REMOTE" "$old" "$cand") ||
    die "compat-reviewed names commits by their old hashes (or compat.py failed): on the candidate, run" \
      "distribution/release/compat.py rebase $REMOTE ${old:0:12} HEAD --write, commit it with a sign-off, push" \
      "update/${base#controller-} again and wait for its checks"
  # main's required checks, without dco (pull requests only: the sign-off is checked above)
  req="$(api "repos/$R/rulesets/$id" --jq '.rules[] | select(.type == "required_status_checks") |
    .parameters.required_status_checks[].context' | grep -vx dco)"
  [ -n "$req" ] || die "no required checks found in the ruleset"
  while IFS= read -r ctx; do
    n="$(api "repos/$R/commits/$cand/check-runs?per_page=100" --jq "[.check_runs[] | select(.name == \"$ctx\" and
      .app.id == $ACTIONS_APP and .status == \"completed\" and .conclusion == \"success\")] | length" 2>/dev/null)" ||
      die "GitHub has no commit $cand (candidate not pushed?)"
    [ "$n" -ge 1 ] || die "check '$ctx' has no successful run on $cand"
    echo "  check ok: $ctx"
  done <<< "$req"
}

land() {
  checks "$@"

  trap 'put ".bypass_actors = []" || echo "ERROR: bypass NOT removed: run base-update.sh bypass-off" >&2' EXIT
  trap 'exit 130' INT TERM
  put '.bypass_actors = [{actor_id: 1, actor_type: "OrganizationAdmin", bypass_mode: "always"}]'
  git -C "$CLONE" push --atomic \
    --force-with-lease="refs/heads/$BRANCH:$old" --force-with-lease="refs/heads/main:$old" \
    "$REMOTE" "$cand:refs/heads/$BRANCH" "$cand:refs/heads/main" ||
    die "push rejected (atomic: neither branch moved); the bypass is removed on exit"
  for b in "$BRANCH" main; do
    [ "$(remote_sha "$b")" = "$cand" ] || die "$REMOTE/$b is not at the candidate after the push"
  done
  echo "==> landed: $BRANCH and main at $cand"
}

case "${1:-}" in
land) shift; land "$@" ;;
check) shift; checks "$@"; echo "==> checks passed (nothing changed)" ;;
bypass-on)  put '.bypass_actors = [{actor_id: 1, actor_type: "OrganizationAdmin", bypass_mode: "always"}]' ;;
bypass-off) put '.bypass_actors = []' ;;
show)
  for r in "$id" "$rid"; do
    api "repos/$R/rulesets/$r" --jq '{name, enforcement, include: .conditions.ref_name.include, bypass_actors,
      rules: [.rules[].type]}'
  done
  api "repos/$R/git/matching-refs/" --jq '.[] | .ref + " " + .object.sha[0:9]'
  ;;
*) sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//' >&2; exit 2 ;;
esac
