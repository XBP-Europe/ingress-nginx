#!/usr/bin/env bash
# Tests of compat.py (upgrade-note decisions) and of what changes.py and release-notes.py make of them, in a
# throwaway repository with a bare remote and releases reserved and published by revision.sh:
#   - check BASE HEAD: commits that change only docs, tests, test data or the e2e suite need no decision; a
#     behaviour change without one is listed, with "Xbp-Compat: none", a note, or a compat-reviewed line it is
#     not; a malformed compat-reviewed line is an error;
#   - release: since the latest published ancestor release (a behaviour change without a decision fails, and
#     changes.py fails with it), and after a rebase onto a new upstream tag: a patch carried over needs nothing
#     new, a new patch and the base itself need a decision; with them, changes.py names the rebase, lists only
#     the new patches, takes the security ids of the upstream commits and the base's note, and the notes say so.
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

# ---- this repository: every behaviour change since its latest release has a decision (the PR check)
check "this repository's compat-reviewed parses" expect-ok python3 -I -c "
import sys; sys.path.insert(0, '$HERE'); import compat, os
os.chdir('$HERE'); compat.load_reviewed('HEAD')"

echo "$pass of $((pass + fail)) cases pass"
[ "$fail" = 0 ]
exit
}
