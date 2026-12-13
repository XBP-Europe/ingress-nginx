#!/usr/bin/env bash
# Tests of compat.py (upgrade-note decisions) and of what changes.py and release-notes.py make of them, in a
# throwaway repository with a bare remote and releases reserved and published by revision.sh:
#   - check BASE HEAD: commits that change only docs, tests, test data or the e2e suite need no decision; a
#     behaviour change without one is listed, with "Xbp-Compat: none", a note, or a compat-reviewed line it is
#     not; a malformed compat-reviewed line is an error;
#   - release: since the latest published ancestor release (a behaviour change without a decision fails, and
#     changes.py fails with it), and after a rebase onto a new upstream tag: a patch carried over needs nothing
#     new, a new patch and the base itself need a decision; with them, changes.py names the rebase, lists only
#     the new patches, takes the security ids of the upstream commits and the base's note, and the notes say so;
#   - rebase OLD NEW (base-update.sh check): compat-reviewed lines naming rewritten commits fail until --write
#     puts their counterparts' hashes in; a conflict fixed upstream's way is not a change, a released commit
#     dropped or changed and an unreleased one folded into another are listed with the release that has them
#     (by identity for a release from before an earlier rewrite); a dropped reapply is listed.
#
#   distribution/release/test-compat.sh          needs git, python3; nothing outside a temporary directory
{  # parsed as a whole before it runs: bash reads a script while executing it, and editing a running
   # script made it execute shifted code
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REV="$HERE/revision.sh"; CO="$HERE/compat.py"; CH="$HERE/changes.py"; NOTES="$HERE/release-notes.py"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
git config --global user.name test; git config --global user.email test@example.invalid
git config --global init.defaultBranch main; git config --global advice.detachedHead false
pass=0; fail=0
check() { # NAME expect-ok|expect-fail COMMAND...: exit 0, or exit 1 ($T/last: the previous check's output)
  local name="$1" want="$2" rc=0; shift 2
  [ ! -e "$T/out" ] || cp "$T/out" "$T/last"
  "$@" > "$T/out" 2>&1 || rc=$?
  if { [ "$want" = expect-ok ] && [ "$rc" = 0 ]; } || { [ "$want" = expect-fail ] && [ "$rc" = 1 ]; }; then
    pass=$((pass + 1)); echo "ok    $name"
  else
    fail=$((fail + 1)); echo "FAIL  $name (exit $rc)"; sed 's/^/        /' "$T/out"
  fi
}
# shellcheck disable=SC2317  # called through check
out_has() { grep -qF -- "$1" "$T/last"; }    # TEXT: the previous check's output has it
# shellcheck disable=SC2317
jqe() { python3 -I -c 'import json, sys; d = json.load(open(sys.argv[1])); sys.exit(0 if eval(sys.argv[2].strip()) else 1)' "$@"; }
commit() { # PATH MESSAGE [TRAILER]: change PATH and commit
  mkdir -p "$(dirname "$1")"; echo "$RANDOM $2" >> "$1"; git add "$1"
  if [ -n "${3:-}" ]; then git commit -qm "$2" -m "$3"; else git commit -qm "$2"; fi
  git rev-parse HEAD
}
record() { # COMMIT -> a build record file
  local f; f="$(mktemp -p "$T" rec-XXXXXX.json)"
  python3 -I - "$1" > "$f" <<'PY'
import json, sys
d = "sha256:" + "a" * 64
print(json.dumps({"kind": "build", "source_commit": sys.argv[1], "controller_version": "v1.0.0",
                  "index_digest": d, "platform_digests": {"amd64": d, "arm64": d}, "chart_input_hash": "0123abcd",
                  "certgen": {"index_digest": d, "published_by_this_release": False},
                  "gate_run_url": "https://github.com/example/runs/1", "gate_attestation_digest": d}))
PY
  echo "$f"
}
release() { # COMMIT [publish]: reserve the next N (and publish it); prints N
  local n; n="$("$REV" reserve "$R" "$1" "$(record "$1")")"
  [ "${2:-}" != publish ] || "$REV" published "$R" "$n" >/dev/null
  echo "$n"
}

git init -q --bare "$T/remote.git"; R="$T/remote.git"
git init -q "$T/src"; cd "$T/src"
mkdir -p distribution/release
printf '# the last private revision\n15\n' > distribution/REVISION_FLOOR
for f in internal/a.go internal/a_test.go internal/x/testdata/in.yaml test/e2e/e2e.go cmd/nginx/main.go \
         rootfs/etc/nginx/template/nginx.tmpl rootfs/etc/nginx/lua/b.lua charts/ingress-nginx/values.yaml \
         charts/ingress-nginx/templates/d.yaml charts/ingress-nginx/README.md docs/x.md; do
  mkdir -p "$(dirname "$f")"; echo base > "$f"
done
git add -A; git commit -qm "upstream base"; git tag controller-v1.0.0; U0="$(git rev-parse HEAD)"

# ---- check BASE HEAD (a pull request)
B="$(git rev-parse HEAD)"
commit docs/x.md "docs: words" >/dev/null
commit internal/a_test.go "test: a test" >/dev/null
commit internal/x/testdata/in.yaml "test: data" >/dev/null
commit test/e2e/e2e.go "test(e2e): a case" >/dev/null
commit charts/ingress-nginx/README.md "docs(chart): readme" >/dev/null
check "docs, tests, test data, the e2e suite and the chart README need no decision" expect-ok "$CO" check "$B" HEAD
NO="$(commit internal/a.go "fix(controller): a change")"
commit charts/ingress-nginx/values.yaml "fix(chart): a default" "Xbp-Compat: none" >/dev/null
commit rootfs/etc/nginx/template/nginx.tmpl "fix(template): a change" "Xbp-Compat: set x to keep the old behaviour" >/dev/null
commit rootfs/etc/nginx/lua/b.lua "fix(lua): a change" "Xbp-Compat: None" >/dev/null
check "a behaviour change without a decision is listed" expect-fail "$CO" check "$B" HEAD
check "  … only that one, by its subject and file" expect-ok sh -c "grep -c '^MISSING' '$T/last' | grep -qx 1 && grep -qF 'fix(controller): a change: changes internal/a.go' '$T/last'"
NO2="$(commit cmd/nginx/main.go "fix(controller): a flag")"
commit charts/ingress-nginx/templates/d.yaml "fix(chart): a template" >/dev/null
check "cmd/ and the chart's templates are behaviour too" expect-fail "$CO" check "$B" HEAD
check "  … three listed" expect-ok sh -c "grep -c '^MISSING' '$T/last' | grep -qx 3"
DT="$(git rev-parse HEAD)"
printf '# decisions\n%s none\n%s the flag --x is gone: drop it from extraArgs\n%s none\n' "${NO:0:12}" "$NO2" "$DT" \
  > distribution/release/compat-reviewed
git add -A; git commit -qm "the decisions after the merge"
check "with compat-reviewed lines (12 characters or the full hash) nothing is missing" expect-ok "$CO" check "$B" HEAD
echo "not a decision" >> distribution/release/compat-reviewed; git commit -qam "a broken line"
check "a malformed compat-reviewed line is an error" expect-fail "$CO" check "$B" HEAD
check "  … naming the line" expect-ok out_has "compat-reviewed:5"
git reset -q --hard HEAD~1
# a base line must name an upstream tag the clone has: changes.py places its note by the tag, after the release
# tag is pushed, so the pull-request check and the release gate refuse it before anything is built or tagged
printf 'base controller-v9.9.9 none\n' >> distribution/release/compat-reviewed; git commit -qam "a base line for no tag"
check "a base line naming a tag the repository does not have fails the pull-request check" expect-fail "$CO" check "$B" HEAD
check "  … naming it, with no decision missing" expect-ok sh -c "grep -qF 'UNKNOWN base controller-v9.9.9 ' '$T/last' &&
  grep -qF '0 without an upgrade decision, 1 base line(s) naming an unknown tag' '$T/last' && ! grep -qF 'Give each' '$T/last'"
git reset -q --hard HEAD~1
git tag controller-v1.0.0-xbp.1; git branch -q controller-v1.0.5
printf 'base controller-v1.0.0-xbp.1 none\nbase controller-v1.0.5 none\nbase controller-v1.0.0 none\n' \
  >> distribution/release/compat-reviewed; git commit -qam "base lines naming our tag, a branch and upstream's tag"
check "nor one of our tags or a branch of that name" expect-fail "$CO" check "$B" HEAD
check "  … those two listed, the upstream tag not" expect-ok sh -c "grep -c '^UNKNOWN' '$T/last' | grep -qx 2 &&
  ! grep -qF 'UNKNOWN base controller-v1.0.0 ' '$T/last'"
git reset -q --hard HEAD~1; git tag -d controller-v1.0.0-xbp.1 >/dev/null; git branch -q -D controller-v1.0.5
git push -q "$R" main

# ---- release: same base
[ "$(release "$(git rev-parse HEAD)" publish)" = 16 ]
P1="$(git rev-parse HEAD)"
check "release of 16's own source: nothing since it" expect-ok "$CO" release "$R" HEAD
X="$(commit internal/a.go "fix(controller): another change")"; git push -q "$R" main
check "release after 16: a new behaviour change without a decision fails" expect-fail "$CO" release "$R" HEAD
check "  … since release 16" expect-ok out_has "since release 16"
[ "$(release "$X")" = 17 ]
check "changes.py fails for that release too" expect-fail "$CH" "$R" 17
check "  … for the missing decision" expect-ok out_has "1 change(s) since release 16 without an upgrade decision"
git reset -q --hard "$P1"
commit internal/a.go "fix(controller): another change" "Xbp-Compat: none" >/dev/null; git push -q -f "$R" main
check "with 'Xbp-Compat: none' the release passes" expect-ok "$CO" release "$R" HEAD

# ---- release after a rebase onto a new upstream tag
git checkout -q -b up "$U0"
commit internal/up.go "upstream: a fix" "Fixes CVE-2026-1234." >/dev/null
git tag controller-v1.0.1; U1="$(git rev-parse HEAD)"
git checkout -q -b rebased "$U1"
git cherry-pick "$NO" "$NO2" >/dev/null   # carried over: the same patches as on top of controller-v1.0.0
NEW="$(commit internal/new.go "fix(controller): new on the new base")"
git push -q "$R" rebased
check "after the rebase: the new patch and the base need decisions" expect-fail "$CO" release "$R" HEAD
check "  … the new patch, the base, not the carried-over patches" expect-ok sh -c "
  grep -qF 'fix(controller): new on the new base' '$T/last' && grep -qF 'the upstream base controller-v1.0.1 (rebased from controller-v1.0.0)' '$T/last' &&
  ! grep -qF 'fix(controller): a change' '$T/last' && ! grep -qF 'fix(controller): a flag' '$T/last'"
mkdir -p distribution/release
printf '%s none\nbase controller-v1.0.1 upstream now refuses y: remove it first\n' "$NEW" >> distribution/release/compat-reviewed
git add -A; git commit -qm "decisions for the rebase"; git push -q "$R" rebased
check "with them the rebased release passes" expect-ok "$CO" release "$R" HEAD
check "  … since release 16, rebased" expect-ok out_has "rebased from controller-v1.0.0 onto controller-v1.0.1"
[ "$(release "$(git rev-parse HEAD)")" = 18 ]
"$CH" "$R" 18 > "$T/c18.json"
check "changes.py: previous 16 with the rebase named" expect-ok jqe "$T/c18.json" '
  d["previous"]["n"] == 16 and d["previous"]["rebase"] == {"from": "controller-v1.0.0", "to": "controller-v1.0.1"}'
check "changes.py: only the new patches (the new commit and the decisions)" expect-ok jqe "$T/c18.json" 'd["commits"] == 2'
check "changes.py: the upstream commit's CVE, the base's upgrade note" expect-ok jqe "$T/c18.json" '
  [s["id"] for s in d["security"]] == ["CVE-2026-1234"] and [u["note"] for u in d["upgrade_notes"]] == ["upstream now refuses y: remove it first"]'
z="sha256:$(printf '%064d' 0)"
python3 -I - "$(record "$(git rev-parse HEAD)")" > "$T/rec-notes.json" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
r.update({"build_tag": "v1.0.1-xbp.g0", "base": {"version": "v2.2.26", "index_digest": r["index_digest"],
          "platform_digests": r["platform_digests"]}, "certgen": dict(r["certgen"], tag="v1.6.9-p1",
          platform_digests=r["platform_digests"]), "gate_checks": ["build"]})
print(json.dumps(r))
PY
python3 -I "$NOTES" "$T/rec-notes.json" 18 4.15.7018 "$z" ghcr.io/x/ingress-nginx ghcr.io/x/charts "$T/c18.json" > "$T/notes18.md"
check "18's notes: the rebase with the upstream compare link" expect-ok grep -qF 'Rebased since release 16, from controller-v1.0.0 onto controller-v1.0.1' "$T/notes18.md"
check "18's notes: the base's upgrade note, not 'the same source'" expect-ok sh -c "
  grep -qF -- '- upstream now refuses y: remove it first' '$T/notes18.md' && ! grep -qF 'The same source' '$T/notes18.md'"

# ---- decisions that survive a base update (the review of public #101)
git checkout -q main
UNREL="$(commit internal/unrel.go "fix(controller): merged after 16")"
printf '%s none\n' "$UNREL" >> distribution/release/compat-reviewed
git add -A; git commit -qm "its decision after the merge"; git push -q "$R" main
check "main after 16: the unreleased commit is covered by its compat-reviewed line" expect-ok "$CO" release "$R" HEAD
# upstream rewrites the line next to the one release 16's "a change" appended to: its cherry-pick conflicts
git checkout -q -b up2 "$U1"
printf 'base changed upstream\n' > internal/a.go; git commit -qam "upstream: reword a.go"; git tag controller-v1.0.2
git checkout -q -b update/v1.0.2 controller-v1.0.2
for c in $(git rev-list --reverse --no-merges "$U0..main"); do
  if ! git cherry-pick "$c" >/dev/null 2>&1; then   # resolved: the commit's file with upstream's first line
    git show "$c:internal/a.go" | sed '1s/.*/base changed upstream/' > internal/a.go
    git add -A; GIT_EDITOR=true git cherry-pick --continue >/dev/null
  fi
done
NOP="$(git log --format=%H --grep='^fix(controller): a change$' -1)"
check "  (the conflict fix gives 'a change' another patch id)" expect-ok python3 -I -c "
import sys; sys.path.insert(0, '$HERE'); import compat
sys.exit(0 if compat.patch_id('$NO') != compat.patch_id('$NOP') else 1)"
# the base update's own check (compat.py rebase OLD NEW, in base-update.sh check): what the rebase did to our
# commits, and compat-reviewed lines naming the old hashes
check "rebase: compat-reviewed lines naming rewritten commits fail" expect-fail "$CO" rebase "$R" main HEAD
check "  … all four; nothing changed (the conflict fixed upstream's way changes the same lines) or dropped" expect-ok sh -c "
  grep -c '^REWRITE' '$T/last' | grep -qx 4 && grep -qF ' 0 of them changed, 0 without a counterpart' '$T/last' &&
  ! grep -qE '^(CHANGED|DROPPED|NO MATCH)' '$T/last'"
# a rebase that drops a released commit ('a flag') and folds an unreleased one ('merged after 16') into a released
# one ('a change'): the release after it lists neither, so the base update names them for the base line's note
git checkout -q -b fold controller-v1.0.2
for c in $(git rev-list --reverse --no-merges "$U0..main"); do
  case "$c" in "$NO2"|"$UNREL") continue ;; esac
  if ! git cherry-pick -n "$c" >/dev/null 2>&1; then
    git show "$c:internal/a.go" | sed '1s/.*/base changed upstream/' > internal/a.go
  fi
  [ "$c" != "$NO" ] || git show "$UNREL:internal/unrel.go" > internal/unrel.go
  git add -A; git commit -q -C "$c"
done
check "a rebase that drops one commit and folds another into a third fails for their lines" expect-fail "$CO" rebase "$R" main fold
check "  … 'a change' changed and 'a flag' dropped (both in release 16), 'merged after 16' dropped (not released); two lines to rewrite (one changed: check its decision), two naming a commit without a counterpart" expect-ok sh -c "
  grep -qE '^CHANGED  [0-9a-f]{12} -> [0-9a-f]{12} fix\(controller\): a change \(in release 16\)' '$T/last' &&
  grep -qE '^DROPPED  [0-9a-f]{12} fix\(controller\): a flag \(in release 16\)' '$T/last' &&
  grep -qE '^DROPPED  [0-9a-f]{12} fix\(controller\): merged after 16 \(not released\)' '$T/last' &&
  grep -c '^CHANGED' '$T/last' | grep -qx 1 && grep -c '^DROPPED' '$T/last' | grep -qx 2 &&
  grep -c '^REWRITE' '$T/last' | grep -qx 2 && grep -c '^NO MATCH' '$T/last' | grep -qx 2 &&
  grep -qF \"fix(controller): a change: it changes other lines now, check the decision\" '$T/last'"
check "--write refuses unless HEAD is NEW" expect-fail "$CO" rebase "$R" main update/v1.0.2 --write
check "  … saying so" expect-ok out_has "--write needs HEAD at"
check "--write on NEW" expect-ok "$CO" rebase "$R" main HEAD --write
NOF="$(git log --format=%H --grep='^fix(controller): a change$' -1)"
git commit -qam "compat-reviewed: the rewritten hashes"
check "  … puts the counterparts' full hashes in, keeps the other lines" expect-ok sh -c "
  grep -qx '$NOF none' distribution/release/compat-reviewed && ! grep -qF '${NO:0:12}' distribution/release/compat-reviewed &&
  grep -qF '$NO2 the flag' distribution/release/compat-reviewed && grep -qx '$UNREL none' distribution/release/compat-reviewed"
check "with that commit the lines pass" expect-ok "$CO" rebase "$R" main HEAD
check "  … the changed and dropped commits still listed" expect-ok sh -c "
  grep -c '^CHANGED' '$T/last' | grep -qx 1 && grep -c '^DROPPED' '$T/last' | grep -qx 2 && ! grep -q '^REWRITE' '$T/last'"
check "  … and a rewritten line covers its commit by hash, with no match across a rewrite" expect-ok python3 -I -c "
import sys; sys.path.insert(0, '$HERE'); import compat
sys.exit(0 if compat.load_reviewed('HEAD').note('$NOF') == 'none' else 1)"
# a second base update after an unreleased first one: release 16 has 'a flag' under the hash before both
NO2P="$(git log --format=%H --grep='^fix(controller): a flag$' -1 update/v1.0.2)"
git checkout -q -b drop2 controller-v1.0.2
for c in $(git rev-list --reverse --no-merges controller-v1.0.2..update/v1.0.2); do
  [ "$c" = "$NO2P" ] || git cherry-pick "$c" >/dev/null
done
check "a second base update drops a commit release 16 had before the first rewrote it" expect-fail "$CO" rebase "$R" update/v1.0.2 drop2
check "  … in release 16 all the same (by identity: 16 is from before the first rewrite)" expect-ok sh -c "
  grep -qE '^DROPPED  ${NO2P:0:12} fix\(controller\): a flag \(in release 16\)' '$T/last'"
# a reapply (a cherry-pick of a reverted commit keeps its identity and patch) that a base update drops
git checkout -q -b reap update/v1.0.2
RA="$(commit internal/r.go "fix(controller): r" "Xbp-Compat: none")"
git revert --no-edit "$RA" >/dev/null; git cherry-pick "$RA" >/dev/null; RA2="$(git rev-parse HEAD)"
git checkout -q -b reap-new controller-v1.0.2
for c in $(git rev-list --reverse --no-merges controller-v1.0.2..reap); do [ "$c" = "$RA2" ] || git cherry-pick "$c" >/dev/null; done
check "a base update that drops a reapply but keeps the original" expect-fail "$CO" rebase "$R" reap reap-new
check "  … lists the reapply as dropped, nothing else" expect-ok sh -c "grep -c '^DROPPED' '$T/last' | grep -qx 1 &&
  grep -qE '^DROPPED  ${RA2:0:12} fix\(controller\): r \(not released\)' '$T/last'"
git checkout -q update/v1.0.2
check "after the base update onto controller-v1.0.2: only the base needs a decision" expect-fail "$CO" release "$R" HEAD
check "  … not the conflict-fixed 'a change' (released), not 'merged after 16' (its line names the old hash); how to list the rest" expect-ok sh -c "
  grep -c '^MISSING' '$T/last' | grep -qx 1 && grep -qF 'MISSING the upstream base controller-v1.0.2' '$T/last' &&
  grep -qF \"dropped or changed since release 16: compat.py rebase $R \" '$T/last'"
printf 'base controller-v1.0.2 none\n' >> distribution/release/compat-reviewed; git commit -qam "the base's decision"
check "with the base's line the release passes" expect-ok "$CO" release "$R" HEAD
# two base updates since release 16 (controller-v1.0.1, then controller-v1.0.2): the first one's note stays
printf 'base controller-v1.0.1 the first base update needs z\n' >> distribution/release/compat-reviewed
git commit -qam "the first base's note"; git push -q "$R" HEAD:refs/heads/update/v1.0.2
"$CH" "$R" "$(release "$(git rev-parse HEAD)")" > "$T/c-two.json"
check "two base updates between releases: the intermediate base's note is an upgrade note" expect-ok jqe "$T/c-two.json" '
  [u["note"] for u in d["upgrade_notes"]] == ["the first base update needs z"] and d["previous"]["rebase"]["to"] == "controller-v1.0.2"'
# a base on another upstream release branch: controller-v1.1.0 does not descend from controller-v1.0.0 (a root
# commit with the same tree), with controller-v1.0.99 on its way; both notes stay, oldest first
git checkout -q --orphan up11 "$U0"; git commit -qm "upstream: the 1.1 line"
commit internal/up11.go "upstream: on 1.1" >/dev/null; git tag controller-v1.0.99
commit internal/up11b.go "upstream: 1.1.0" >/dev/null; git tag controller-v1.1.0
git checkout -q -b update/v1.1.0 controller-v1.1.0
for c in $(git rev-list --reverse --no-merges "$U0..main"); do git cherry-pick "$c" >/dev/null; done
printf 'base controller-v1.1.0 moving to 1.1 needs w\nbase controller-v1.0.99 the 1.1 line needs v\n' >> distribution/release/compat-reviewed
git add -A; git commit -qm "the 1.1 decisions"; git push -q "$R" HEAD:refs/heads/update/v1.1.0
check "  (controller-v1.1.0 does not descend from controller-v1.0.0)" expect-fail git merge-base --is-ancestor controller-v1.0.0 controller-v1.1.0
"$CH" "$R" "$(release "$(git rev-parse HEAD)")" > "$T/c-11.json"
check "a base on another upstream branch: its own note and the one in between, oldest first" expect-ok jqe "$T/c-11.json" '
  (d["previous"]["rebase"] == {"from": "controller-v1.0.0", "to": "controller-v1.1.0"} and
   [u["note"] for u in d["upgrade_notes"]] == ["the 1.1 line needs v", "moving to 1.1 needs w"])'
git checkout -q update/v1.0.2

# two base updates between releases, the second onto another upstream branch: controller-v1.0.2 (with the line of
# controller-v1.0.1 recorded on the way), then controller-v1.1.0; both notes stay, oldest first
git checkout -q -b update/v1.1.0-again controller-v1.1.0
for c in $(git rev-list --reverse --no-merges "controller-v1.0.2..update/v1.0.2"); do
  if ! git cherry-pick "$c" >/dev/null 2>&1; then
    for f in $(git diff --name-only --diff-filter=U); do git checkout -q --theirs -- "$f"; done
    git add -A; GIT_EDITOR=true git cherry-pick --continue >/dev/null
  fi
done
printf 'base controller-v1.1.0 moving to 1.1 needs w\n' >> distribution/release/compat-reviewed
git commit -qam "the 1.1 decision"; git push -q "$R" HEAD:refs/heads/update/v1.1.0-again
"$CH" "$R" "$(release "$(git rev-parse HEAD)")" > "$T/c-11b.json"
check "two base updates, the second onto another upstream branch: both notes, oldest first" expect-ok jqe "$T/c-11b.json" '
  [u["note"] for u in d["upgrade_notes"]] == ["the first base update needs z", "moving to 1.1 needs w"]'
printf 'base controller-v9.9.9 a typo\n' >> distribution/release/compat-reviewed; git commit -qam "a base line for no tag"
git push -q "$R" HEAD:refs/heads/update/v1.1.0-again
check "the release gate refuses a base line naming a tag the repository does not have, before the build" expect-fail "$CO" release "$R" HEAD
check "  … naming it" expect-ok out_has "UNKNOWN base controller-v9.9.9 "
check "changes.py refuses it too" expect-fail "$CH" "$R" "$(release "$(git rev-parse HEAD)")"
check "  … for the line, not for a decision" expect-ok sh -c "grep -qF '1 base line(s) in distribution/release/compat-reviewed naming an unknown tag' '$T/last' &&
  ! grep -qF 'without an upgrade decision' '$T/last'"
git checkout -q update/v1.0.2

# the same in a fresh clone after main was replaced: the listed commit is fetched by its hash
git push -q -f "$R" HEAD:main; git push -q "$R" controller-v1.0.0 controller-v1.0.1 controller-v1.0.2
git -C "$R" config uploadpack.allowAnySHA1InWant true
git clone -q --no-local "file://$R" "$T/fresh"   # through the transport, as CI: no unreachable objects
check "a fresh clone without the old commit fetches it by hash and passes" expect-ok sh -c "cd '$T/fresh' && '$CO' release origin HEAD"
# once the server has collected the old commit, the line covers nothing: the release names it
git -C "$R" reflog expire --expire=now --all; git -C "$R" gc -q --prune=now
rm -rf "$T/fresh"; git clone -q --no-local "file://$R" "$T/fresh"   # through the transport, as CI: no unreachable objects
check "  … and once the server collected the old commit, the line covers nothing" expect-fail sh -c "cd '$T/fresh' && '$CO' release origin HEAD"
check "  … 'merged after 16' listed" expect-ok out_has "fix(controller): merged after 16"
rm -rf "$T/fresh"
# a rewrite on the same base (no new upstream tag): not called a rebase, no base decision
git checkout -q -b same "$U0"
for c in $(git rev-list --reverse --no-merges "$U0..main"); do git cherry-pick "$c" >/dev/null; done
check "a rewrite on controller-v1.0.0 itself: no base decision, not 'rebased'" expect-ok "$CO" release "$R" HEAD
check "  … since release 16, not rebased" expect-ok sh -c "grep -qF 'since release 16' '$T/last' && ! grep -qF 'rebased' '$T/last'"
# a compat-reviewed line wins over a trailer (to correct a wrong "none")
git checkout -q main
WRONG="$(commit internal/w.go "fix(controller): wrongly none" "Xbp-Compat: none")"
printf '%s the w setting is now required\n' "$WRONG" >> distribution/release/compat-reviewed; git commit -qam "correct it"
check "a compat-reviewed line wins over the commit's trailer" expect-ok python3 -I -c "
import sys; sys.path.insert(0, '$HERE'); import compat
sys.exit(0 if compat.decisions('$WRONG', compat.load_reviewed('HEAD')) == ['the w setting is now required'] else 1)"
# a reapplied change repeats the patch of a listed commit that is still in the history: it is another change, with
# its own decision (the identity and patch match is for hashes a base update rewrote)
O="$(commit internal/o.go "fix(controller): o")"
printf '%s none\n' "$O" >> distribution/release/compat-reviewed; git commit -qam "o decided"
git revert --no-edit "$O" >/dev/null; RB="$(git rev-parse HEAD)"
git revert --no-edit HEAD >/dev/null; O2="$(git rev-parse HEAD)"
check "  (the reapply has the listed commit's patch)" expect-ok python3 -I -c "
import sys; sys.path.insert(0, '$HERE'); import compat
sys.exit(0 if compat.patch_id('$O2') == compat.patch_id('$O') else 1)"
check "a reapply without a decision of its own is listed, not covered by the original's line" expect-fail "$CO" check "$RB" HEAD
check "  … the reapply" expect-ok out_has 'Reapply "fix(controller): o"'
git commit -q --amend -m "$(git log -1 --format=%B)" -m "Xbp-Compat: the o setting is back"; O2="$(git rev-parse HEAD)"
check "a reapply's own note, not the original's 'none'" expect-ok python3 -I -c "
import sys; sys.path.insert(0, '$HERE'); import compat
sys.exit(0 if compat.decisions('$O2', compat.load_reviewed('HEAD')) == ['the o setting is back'] else 1)"
check "our chart overlay is behaviour, its README is not" expect-ok python3 -I -c "
import sys; sys.path.insert(0, '$HERE'); import compat
b = compat.BEHAVIOUR.search
sys.exit(0 if b('distribution/chart/values.yaml') and b('distribution/chart/templates/p.yaml') and not b('distribution/chart/README.md') else 1)"
# a release whose source has no compat-reviewed (made before the decisions existed, re-published): not held to them
git checkout -q -b legacy "$P1"
git rm -q distribution/release/compat-reviewed; git commit -qm "before the decisions"
L="$(commit internal/legacy.go "fix(controller): old style")"; git push -q "$R" legacy
LN="$(release "$L")"
check "changes.py of a release whose source has no compat-reviewed: not held to the decisions" expect-ok "$CH" "$R" "$LN"
# after a base update's release, a reapply of a rewritten listed commit: the listed hash is no longer in the history
# (its rewritten twin is), and the reapply is another change all the same (the identity and patch match is only for
# a release across the rewrite)
git checkout -q update/v1.0.2
RW="$(release "$(git rev-parse HEAD)" publish)"
UNRP="$(git log --format=%H --grep='^fix(controller): merged after 16$' -1)"
check "  (the base update rewrote 'merged after 16', listed by its old hash)" expect-ok sh -c "
  [ '$UNRP' != '$UNREL' ] && grep -qF '$UNREL none' distribution/release/compat-reviewed"
git revert --no-edit "$UNRP" >/dev/null; RB2="$(git rev-parse HEAD)"
git revert --no-edit HEAD >/dev/null
printf '%s none\n' "$RB2" >> distribution/release/compat-reviewed; git commit -qam "the revert decided"
git push -q "$R" HEAD:refs/heads/update/v1.0.2
check "after a base update, a reapply of a rewritten listed commit needs its own decision: the pull request" expect-fail "$CO" check "$RB2" HEAD
check "  … the release after $RW" expect-fail "$CO" release "$R" HEAD
check "  … the reapply listed, since that release, not rebased" expect-ok sh -c "
  grep -qF 'Reapply \"fix(controller): merged after 16\"' '$T/last' && grep -qF 'since release $RW ' '$T/last' && ! grep -qF rebased '$T/last'"

# ---- this repository: every behaviour change since its latest release has a decision (the PR check)
check "this repository's compat-reviewed parses" expect-ok python3 -I -c "
import sys; sys.path.insert(0, '$HERE'); import compat, os
os.chdir('$HERE'); compat.load_reviewed('HEAD')"

echo "$pass of $((pass + fail)) cases pass"
[ "$fail" = 0 ]
exit
}
