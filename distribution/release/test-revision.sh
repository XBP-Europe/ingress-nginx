#!/usr/bin/env bash
# Tests of revision.sh (plan §7 steps 3 and 8) in throwaway git repositories with a bare remote: the next N
# with no tags, with tags below the floor and above it; a reservation and its record read back; records the
# release must refuse; concurrent reservations from several clones get distinct, consecutive numbers; no
# floor, no release; the states and the abandon rules.
#
#   distribution/release/test-revision.sh          needs git, python3; nothing outside a temporary directory
{  # parsed as a whole before it runs: bash reads a script while executing it, and editing a running
   # script made it execute shifted code
set -euo pipefail
REV="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/revision.sh"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
git config --global user.name test; git config --global user.email test@example.invalid
git config --global init.defaultBranch main; git config --global advice.detachedHead false
pass=0; fail=0
check() { # NAME expect-ok|expect-fail COMMAND...
  local name="$1" want="$2" rc=0; shift 2
  "$@" > "$T/out" 2>&1 || rc=$?
  if { [ "$want" = expect-ok ] && [ "$rc" = 0 ]; } || { [ "$want" = expect-fail ] && [ "$rc" = 1 ]; }; then
    pass=$((pass + 1)); echo "ok    $name"
  else
    fail=$((fail + 1)); echo "FAIL  $name (exit $rc)"; sed 's/^/        /' "$T/out"
  fi
}
# shellcheck disable=SC2317  # called through check
equals() { [ "$("${@:2}")" = "$1" ]; }       # EXPECTED COMMAND...

git init -q --bare "$T/remote.git"
git init -q "$T/src"; cd "$T/src"; mkdir distribution
printf '# the last revision of the private releases\n15\n' > distribution/REVISION_FLOOR
git add -A; git commit -qm floor; git push -q "$T/remote.git" main
C="$(git rev-parse HEAD)"; R="$T/remote.git"
record() { # COMMIT KIND [overrides as python dict literal] -> a new record file
  local f; f="$(mktemp -p "$T" rec-XXXXXX.json)"
  python3 -I - "$1" "$2" "${3:-{\}}" > "$f" <<'PY'
import ast, json, sys
d = "sha256:" + "a" * 64
r = {"kind": sys.argv[2], "source_commit": sys.argv[1], "controller_version": "v1.15.19",
     "index_digest": d, "platform_digests": {"amd64": d, "arm64": "sha256:" + "b" * 64},
     "chart_input_hash": "0123abcd", "certgen": {"index_digest": d, "published_by_this_release": False},
     "gate_run_url": "https://github.com/example/runs/1", "gate_attestation_digest": d}
if sys.argv[2] == "refresh":
    r.update({"refresh_of": d, "guard_verdict": "pass", "dbip": {"release": "2026-12", "sha256": "c" * 64},
              "apk_set_digests": {"amd64": d, "arm64": d}})
r.update(ast.literal_eval(sys.argv[3]))
print(json.dumps({k: v for k, v in r.items() if v is not None}))
PY
  echo "$f"
}
B="$(record "$C" build)"

check "no tags: N = floor + 1 = 16" expect-ok equals 16 "$REV" next "$R" "$C"
for n in 3 10; do git push -q "$R" "$C:refs/tags/xbp-rev/$n"; done
check "tags below the floor: still 16" expect-ok equals 16 "$REV" next "$R" "$C"
check "reserve takes 16" expect-ok equals 16 "$REV" reserve "$R" "$C" "$B"
check "then the next is 17" expect-ok equals 17 "$REV" next "$R" "$C"
check "the record reads back as written" expect-ok python3 -I -c '
import json, subprocess, sys
got = json.loads(subprocess.run([sys.argv[1], "record", sys.argv[2], "16"], capture_output=True, text=True, check=True).stdout)
res = got.pop("reservation")
sys.exit(got != json.load(open(sys.argv[3])) or len(res["id"]) != 36)' "$REV" "$R" "$B"
check "reserving 16 again is impossible: the tag exists" expect-fail git push -q "$R" "$C:refs/tags/xbp-rev/16"
git push -q "$R" "$C:refs/tags/xbp-rev/40"
check "a tag above the floor: 41" expect-ok equals 41 "$REV" next "$R" "$C"

check "a valid refresh record" expect-ok "$REV" check-record "$(record "$C" refresh)"
check "a record without a gate attestation is refused" expect-fail "$REV" check-record "$(record "$C" build "{'gate_attestation_digest': None}")"
check "a refresh without a guard verdict is refused" expect-fail "$REV" check-record "$(record "$C" refresh "{'guard_verdict': None}")"
check "a refresh with the verdict fail is refused" expect-fail "$REV" check-record "$(record "$C" refresh "{'guard_verdict': 'fail'}")"
A64="sha256:$(printf 'a%.0s' {1..64})"
check "a refresh that publishes a certgen is refused" expect-fail "$REV" check-record "$(record "$C" refresh "{'certgen': {'index_digest': '$A64', 'published_by_this_release': True}}")"
check "a record of another commit is refused" expect-fail "$REV" reserve "$R" "$C" "$(record "$(printf 'f%.0s' {1..40})" build)"

# four releases at once, from two clones (two in each): distinct, consecutive numbers
for i in 1 2; do git clone -q "$R" "$T/clone$i"; done
pids=()
for i in 1 2; do for j in 1 2; do
  (cd "$T/clone$i" && "$REV" reserve "$R" "$C" "$B" > "$T/n-$i-$j" 2> "$T/e-$i-$j") & pids+=($!)
done; done
ok=1; for p in "${pids[@]}"; do wait "$p" || ok=0; done
check "four concurrent reservations all succeed" expect-ok test "$ok" = 1
check "and get 41, 42, 43, 44" expect-ok equals "41 42 43 44" sh -c "cat '$T'/n-* | sort -n | tr '\n' ' ' | sed 's/ \$//'"

git checkout -q --orphan nofloor; git rm -rqf .; git commit -q --allow-empty -m "no floor"
check "a commit without REVISION_FLOOR cannot release" expect-fail "$REV" next "$R" HEAD
git checkout -q main

check "state of 16: reserved" expect-ok equals reserved "$REV" state "$R" 16
git push -q "$R" "$C:refs/tags/controller-v1.15.19-xbp.16"
check "with its release tag: published" expect-ok equals published "$REV" state "$R" 16
check "a published revision cannot be abandoned" expect-fail "$REV" abandon "$R" 16 "test"
check "a reserved one can" expect-ok "$REV" abandon "$R" 42 "gate passed, publish failed; superseded by 43"
check "state of 42: abandoned" expect-ok equals abandoned "$REV" state "$R" 42
check "abandoning twice is refused" expect-fail "$REV" abandon "$R" 42 "again"
check "an unreserved number cannot be abandoned" expect-fail "$REV" abandon "$R" 99 "test"
check "the abandon reason is the tag's message" expect-ok sh -c "git fetch -q '$R' refs/tags/xbp-abandoned/42 && git cat-file -p FETCH_HEAD | grep -qx 'gate passed, publish failed; superseded by 43'"

check "published: the release tag of a reserved revision, on its commit" expect-ok equals controller-v1.15.19-xbp.43 "$REV" published "$R" 43
check "state of 43: published" expect-ok equals published "$REV" state "$R" 43
check "the release tag is on the record's commit" expect-ok sh -c "[ \"\$(git ls-remote '$R' 'refs/tags/controller-v1.15.19-xbp.43^{}' | cut -f1)\" = '$C' ]"
check "published again: no change" expect-ok equals controller-v1.15.19-xbp.43 "$REV" published "$R" 43
check "an abandoned revision is not published" expect-fail "$REV" published "$R" 42
check "an unreserved number is not published" expect-fail "$REV" published "$R" 98
git push -q "$R" "$(git commit-tree -m other "$C^{tree}"):refs/tags/controller-v1.15.19-xbp.44"
check "a release tag on another commit is refused" expect-fail "$REV" published "$R" 44
check "a reserved revision cannot be withdrawn" expect-fail "$REV" withdraw "$R" 41 "test"
check "a published one can" expect-ok equals xbp-withdrawn/43 "$REV" withdraw "$R" 43 "broke TLS passthrough; back to 16"
check "state of 43: withdrawn" expect-ok equals withdrawn "$REV" state "$R" 43
check "a withdrawn revision cannot be withdrawn again" expect-fail "$REV" withdraw "$R" 43 "again"
echo "$pass of $((pass + fail)) cases pass"
[ "$fail" = 0 ]
exit
}
