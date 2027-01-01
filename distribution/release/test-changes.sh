#!/usr/bin/env bash
# Tests of changes.py and the sections release-notes.py makes of it, in a throwaway repository with a bare
# remote and releases reserved and published by revision.sh:
#   - the first release (16): no previous release, no commits listed;
#   - 17 after three commits: previous 16, the CVE and GHSA ids with their commits, the Xbp-Compat note, the
#     Kubernetes versions of the kind node images; the notes' Compatibility and Security fixes sections;
#     the exposure of each fixed id (distribution/release/exposure) and the components' known issues; a data file
#     with a bad line, an id twice or evidence that does not exist is refused, and this repository's own are valid;
#   - 18, a refresh of 17's source: no commits;
#   - 19 on a branch from 16's source: previous 16 (17 and 18 are not its ancestors), its own commit only;
#   - 21 after 20, which was reserved but never published: previous 19, not 20;
#   - chart-only.sh (release.yml, mode chart-only): the chart, docs, tests and CI tooling may change since the
#     images' release; a file that reaches the images (anything under rootfs/, a change reverted since), a
#     commit that does not descend from it, or a failing git log refuses.
#
#   distribution/release/test-changes.sh          needs git, python3; nothing outside a temporary directory
{  # parsed as a whole before it runs: bash reads a script while executing it, and editing a running
   # script made it execute shifted code
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REV="$HERE/revision.sh"; CH="$HERE/changes.py"; NOTES="$HERE/release-notes.py"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
git config --global user.name test; git config --global user.email test@example.invalid
git config --global init.defaultBranch main; git config --global advice.detachedHead false
pass=0; fail=0
check() { # NAME COMMAND...: the command succeeds
  local name="$1" rc=0; shift
  "$@" > "$T/out" 2>&1 || rc=$?
  if [ "$rc" = 0 ]; then pass=$((pass + 1)); echo "ok    $name"
  else fail=$((fail + 1)); echo "FAIL  $name (exit $rc)"; sed 's/^/        /' "$T/out"; fi
}
# shellcheck disable=SC2317  # called through check
jqe() { python3 -I -c 'import json, sys; d = json.load(open(sys.argv[1])); sys.exit(0 if eval(sys.argv[2].strip()) else 1)' "$@"; }

git init -q --bare "$T/remote.git"; R="$T/remote.git"
git init -q "$T/src"; cd "$T/src"; mkdir -p distribution/smoke .github/workflows
printf '# the last private revision\n15\n' > distribution/REVISION_FLOOR
printf 'image: kindest/node:v1.35.8@sha256:%064d\n' 0 > .github/workflows/suites.yml
printf 'NODE_IMAGE="${NODE_IMAGE:-kindest/node:v1.37.0@sha256:%064d}"\n' 0 > distribution/smoke/kind-smoke.sh
git add -A; git commit -qm base; git push -q "$R" main
record() { # COMMIT KIND -> a release record file
  local f; f="$(mktemp -p "$T" rec-XXXXXX.json)"
  python3 -I - "$1" "$2" > "$f" <<'PY'
import json, sys
d = "sha256:" + "a" * 64
r = {"kind": sys.argv[2], "source_commit": sys.argv[1], "controller_version": "v1.15.19",
     "index_digest": d, "platform_digests": {"amd64": d, "arm64": d}, "chart_input_hash": "0123abcd",
     "certgen": {"index_digest": d, "published_by_this_release": False},
     "gate_run_url": "https://github.com/example/runs/1", "gate_attestation_digest": d}
if sys.argv[2] == "refresh":
    r.update({"refresh_of": d, "guard_verdict": "pass", "dbip": {"release": "2026-12", "sha256": "c" * 64},
              "apk_set_digests": {"amd64": d, "arm64": d}})
print(json.dumps(r))
PY
  echo "$f"
}
release() { # COMMIT KIND [publish]: reserve the next N for COMMIT (and publish it); prints N
  local n; n="$("$REV" reserve "$R" "$1" "$(record "$1" "$2")")"
  [ "${3:-}" != publish ] || "$REV" published "$R" "$n" >/dev/null
  echo "$n"
}
A="$(git rev-parse HEAD)"
[ "$(release "$A" build publish)" = 16 ]
"$CH" "$R" 16 > "$T/c16.json"
check "16, the first release: no previous release, no commits" jqe "$T/c16.json" 'd["previous"] is None and d["commits"] == 0 and d["security"] == []'

git commit -q --allow-empty -m "fix(nginx): a fix" -m "Fixes CVE-2026-141128; cites CVE-2026-137663." -m "Xbp-Fixes: CVE-2026-141128"
git commit -q --allow-empty -m "fix(controller): another" -m "Advisory GHSA-2c3f-4g5h-6j7m; again CVE-2026-141128."
ANOTHER="$(git rev-parse HEAD)"
# fixes before the trailer existed: the commit in the range counts, one outside it (A, release 16's) does not
mkdir -p distribution/vex
printf '# test\n%s GHSA-2c3f-4g5h-6j7m\n%s CVE-2026-0002\n' "$ANOTHER" "$A" > distribution/vex/fixed-before-trailers
git add distribution/vex; git commit -q -m "the fixes before the trailer"
mkdir -p distribution/release
printf '# test\nCVE-2026-137663 not-reachable distribution/smoke/kind-smoke.sh the code is not built\n\nCVE-2026-141128 needs distribution/smoke/kind-smoke.sh `some-setting: "on"`\n' \
  > distribution/release/exposure
printf '# test\ncrs 4.32.0 Rule 1 matches too much ([x #1](https://example.invalid/1)).\n' > distribution/release/known-issues
git add distribution/release; git commit -q -m "ci: the exposure and the known issues"
git commit -q --allow-empty -m "ci: a workflow change"
git commit -q --allow-empty -m "feat: a changed default" -m "Body." -m "Xbp-Patch: 0021
Xbp-Compat: the default of some-setting is now off; set it to keep the old behaviour"
B="$(git rev-parse HEAD)"; git push -q "$R" main
[ "$(release "$B" build publish)" = 17 ]
"$CH" "$R" 17 > "$T/c17.json"
check "17: previous 16, six commits, listed oldest first" jqe "$T/c17.json" '
  (d["previous"]["n"] == 16 and d["commits"] == 6 and len(d["changes"]) == 6 and
   d["changes"][0]["subject"] == "fix(nginx): a fix" and d["changes"][-1]["subject"] == "feat: a changed default")'
check "17: fixed by the trailer and by the file, not what is only named or outside the range" jqe "$T/c17.json" '
  {f["id"]: len(f["commits"]) for f in d["fixed"]} == {"CVE-2026-141128": 1, "GHSA-2c3f-4g5h-6j7m": 1}'
check "17: the CVE and GHSA ids, each with the commits naming it" jqe "$T/c17.json" '
  {s["id"]: len(s["commits"]) for s in d["security"]} == {"CVE-2026-137663": 1, "CVE-2026-141128": 2, "GHSA-2c3f-4g5h-6j7m": 1}'
check "17: the exposure: from the file, unknown for a fixed id without a line; 16 has no file, so none" jqe "$T/c17.json" '
  ({s["id"]: s["exposure"]["class"] for s in d["security"]} ==
   {"CVE-2026-137663": "not-reachable", "CVE-2026-141128": "needs", "GHSA-2c3f-4g5h-6j7m": "unknown"}
   and [k["component"] for k in d["known_issues"]] == ["crs"])'
check "  … and release 16, from before the files, has no known issues" jqe "$T/c16.json" 'd["known_issues"] == []'
check "17: the Xbp-Compat note" jqe "$T/c17.json" '
  [u["note"] for u in d["upgrade_notes"]] == ["the default of some-setting is now off; set it to keep the old behaviour"]'
check "17: the Kubernetes versions of the kind node images" jqe "$T/c17.json" 'd["kubernetes"] == ["1.35", "1.37"]'
z="sha256:$(printf '%064d' 0)"
python3 -I - "$(record "$B" build)" > "$T/rec-notes.json" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
r.update({"build_tag": "v1.15.19-xbp.g0", "base": {"version": "v2.2.26", "index_digest": r["index_digest"],
          "platform_digests": r["platform_digests"]}, "certgen": dict(r["certgen"], tag="v1.6.9-p1",
          platform_digests=r["platform_digests"]), "gate_checks": ["build"]})
r["versions"] = {"nginx": "1.31.11", "modsecurity": "3.0.19", "crs": "4.32.0", "go": "1.27.5"}
print(json.dumps(r))
PY
python3 -I "$NOTES" "$T/rec-notes.json" 17 4.15.7017 "$z" ghcr.io/x/ingress-nginx ghcr.io/x/charts "$T/c17.json" > "$T/notes17.md"
check "17's notes: Changes lists the fixes, the feature and the untyped commit, with links" sh -c "
  grep -qE '^- fix\(nginx\): a fix \(\[\`[0-9a-f]{12}\`\]\(https://github.com/.+/commit/[0-9a-f]{40}\)\)$' '$T/notes17.md' &&
  grep -qF -- '- feat: a changed default (' '$T/notes17.md' && grep -qF -- '- the fixes before the trailer (' '$T/notes17.md' &&
  grep -qF '([all 6 commits](' '$T/notes17.md'"
check "  … and the CI commits only as a count" sh -c "
  ! grep -qF 'a workflow change' '$T/notes17.md' && grep -qF -- '- and 2 commit(s) to CI, tooling and tests' '$T/notes17.md'"
check "17's notes: Contents names the versions, OWASP CRS among them" grep -qxF -- \
  '- nginx 1.31.11, libmodsecurity 3.0.19, OWASP CRS 4.32.0, Go 1.27.5.' "$T/notes17.md"
jq '.versions |= del(.crs)' "$T/rec-notes.json" > "$T/rec-notes-nocrs.json"
check "  … and a record without it (before release 25) leaves it out" sh -c "
  python3 -I '$NOTES' '$T/rec-notes-nocrs.json' 17 4.15.7017 '$z' ghcr.io/x/ingress-nginx ghcr.io/x/charts |
  grep -qxF -- '- nginx 1.31.11, libmodsecurity 3.0.19, Go 1.27.5.'"
check "17's notes: Compatibility with the Kubernetes versions" grep -qF 'Tested in kind on Kubernetes 1.35 and 1.37' "$T/notes17.md"
check "17's notes: the upgrade note" grep -qF -- '- the default of some-setting is now off' "$T/notes17.md"
check "17's notes: Security fixes lists the three ids" sh -c "grep -c -E '^- (CVE|GHSA)-' '$T/notes17.md' | grep -qx 3"
check "17's notes: the exposure of each id, with its evidence" sh -c "
  grep -qE '^- CVE-2026-137663: .* a fix\. Exposure: not reachable: the code is not built \(\[evidence\]\(https://.+/blob/$B/distribution/smoke/kind-smoke\.sh\)\)\.\$' '$T/notes17.md' &&
  grep -qF 'Exposure: needs \`some-setting: \"on\"\` (' '$T/notes17.md' &&
  grep -qE '^- GHSA-2c3f-4g5h-6j7m: .* another\. Exposure: unknown, not tested by us\.\$' '$T/notes17.md'"
check "17's notes: the component's known issue" grep -qxF -- \
  '- OWASP CRS 4.32.0: Rule 1 matches too much ([x #1](https://example.invalid/1)).' "$T/notes17.md"
check "17's notes render with the sections in order" python3 -I -c '
import sys
s = open(sys.argv[1]).read()
i = [s.index(h) for h in ("## Contents", "## Changes", "## Compatibility", "## Security fixes", "## Gate")]
sys.exit(0 if i == sorted(i) else 1)' "$T/notes17.md"
check "the notes without CHANGES have neither section" sh -c "
  python3 -I '$NOTES' '$T/rec-notes.json' 17 4.15.7017 '$z' ghcr.io/x/ingress-nginx ghcr.io/x/charts |
  grep -qE '^## (Compatibility|Security fixes)' && exit 1 || exit 0"

# a build's or a refresh's Trivy reports: the fixable HIGH/CRITICAL findings are Known issues, once each; those in
# the OS packages with their architectures (a fix not published for them yet), those in the binaries with targets
for a in amd64 arm64; do
  python3 -I - > "$T/trivy-$a.json" <<'PY2'
import json
go = {"Target": "nginx-ingress-controller", "Class": "lang-pkgs", "Type": "gobinary", "Vulnerabilities": [
    {"VulnerabilityID": "CVE-2026-85280", "PkgName": "github.com/go-openapi/swag/yamlutils", "InstalledVersion": "v0.25.5",
     "FixedVersion": "0.27.1", "Severity": "HIGH"},
    {"VulnerabilityID": "CVE-2026-1", "PkgName": "golang.org/x/text", "InstalledVersion": "v0.1.0", "FixedVersion": "0.2.0",
     "Severity": "LOW"},
    {"VulnerabilityID": "CVE-2026-2", "PkgName": "golang.org/x/net", "InstalledVersion": "v0.1.0", "Severity": "CRITICAL"}]}
os_ = {"Target": "alpine 3.24", "Class": "os-pkgs", "Vulnerabilities": [
    {"VulnerabilityID": "CVE-2026-3", "PkgName": "zlib", "InstalledVersion": "1.3", "FixedVersion": "1.3.1", "Severity": "HIGH"}]}
print(json.dumps({"Results": [go, os_]}))
PY2
done
python3 -I "$NOTES" "$T/rec-notes.json" 17 4.15.7017 "$z" ghcr.io/x/ingress-nginx ghcr.io/x/charts "$T/c17.json" \
  "$T/trivy-amd64.json" "$T/trivy-arm64.json" > "$T/notes-known.md"
check "the notes: the Go finding as a Known issue, once across platforms" sh -c "
  grep -c 'CVE-2026-85280' '$T/notes-known.md' | grep -qx 1 &&
  grep -qF -- '- HIGH CVE-2026-85280: github.com/go-openapi/swag/yamlutils v0.25.5, fixed in 0.27.1 (nginx-ingress-controller)' '$T/notes-known.md'"
check "  … the OS package finding with both architectures, once" sh -c "
  grep -c 'CVE-2026-3:' '$T/notes-known.md' | grep -qx 1 &&
  grep -qF -- '- HIGH CVE-2026-3: zlib 1.3, fixed in 1.3.1 (amd64, arm64)' '$T/notes-known.md'"
check "  … not the LOW one or the unfixed one" sh -c "
  ! grep -qE 'CVE-2026-(1|2)[^0-9]' '$T/notes-known.md'"
check "  … before the Gate, the component's first, under one heading; 16's notes have no Known issues" sh -c "
  python3 -I -c 'import sys; s = open(sys.argv[1]).read(); sys.exit(0 if s.count(\"## Known issues\") == 1 and s.index(\"## Known issues\") < s.index(\"- OWASP CRS 4.32.0: Rule 1\") < s.index(\"CVE-2026-3:\") < s.index(\"## Gate\") else 1)' '$T/notes-known.md' &&
  ! python3 -I '$NOTES' '$T/rec-notes.json' 16 4.15.7016 '$z' ghcr.io/x/ingress-nginx ghcr.io/x/charts '$T/c16.json' | grep -q '## Known issues'"

[ "$(release "$B" refresh publish)" = 18 ]
"$CH" "$R" 18 > "$T/c18.json"
check "18, a refresh of 17's source: previous 17, no commits" jqe "$T/c18.json" 'd["previous"]["n"] == 17 and d["commits"] == 0'
python3 -I - "$(record "$B" refresh)" > "$T/rec-notes18.json" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
r.update({"build_tag": "v1.15.19-xbp.g0", "base": {"version": "v2.2.26", "index_digest": r["index_digest"],
          "platform_digests": r["platform_digests"]}, "certgen": dict(r["certgen"], tag="v1.6.9-p1",
          platform_digests=r["platform_digests"]), "gate_checks": ["build"]})
print(json.dumps(r))
PY
python3 -I "$NOTES" "$T/rec-notes18.json" 18 4.15.7018 "$z" ghcr.io/x/ingress-nginx ghcr.io/x/charts "$T/c18.json" > "$T/notes18.md"
check "18's notes (a refresh): Changes says no source change, an OS refresh" grep -qF \
  "No source change since release 17: this OS refresh rebuilds release 17's images" "$T/notes18.md"

git checkout -q -b side "$A"; git commit -q --allow-empty -m "fix: on the side" -m "CVE-2026-1"
S="$(git rev-parse HEAD)"; git push -q "$R" side
[ "$(release "$S" build publish)" = 19 ]
"$CH" "$R" 19 > "$T/c19.json"
check "19 on a branch from 16: previous 16, its own commit only" jqe "$T/c19.json" 'd["previous"]["n"] == 16 and d["commits"] == 1 and d["security"] == []'

git commit -q --allow-empty -m "fix: twenty"; C20="$(git rev-parse HEAD)"; git push -q "$R" side
[ "$(release "$C20" build)" = 20 ]
git commit -q --allow-empty -m "fix: twenty-one"; C21="$(git rev-parse HEAD)"; git push -q "$R" side
[ "$(release "$C21" build)" = 21 ]
"$CH" "$R" 21 > "$T/c21.json"
check "21 after the unpublished 20: previous 19, two commits" jqe "$T/c21.json" 'd["previous"]["n"] == 19 and d["commits"] == 2'

# the data files: a line that is not valid stops the release's notes, and the pull request that adds it (below)
git checkout -q -b data "$B"
data() { # FILE LINE: a commit with that line in distribution/release/FILE
  printf '%s\n' "$2" > "distribution/release/$1"; git add -A; git commit -q -m "data"; git rev-parse HEAD
}
for l in 'CVE-2026-1111 maybe distribution/smoke/kind-smoke.sh x' 'CVE-2026-1111 reachable distribution/none.sh x' \
    'CVE-2026-1 reachable distribution/smoke/kind-smoke.sh x' 'CVE-2026-1111 reachable distribution/smoke/kind-smoke.sh' \
    $'CVE-2026-1111 needs distribution/smoke/kind-smoke.sh x\nCVE-2026-1111 reachable distribution/smoke/kind-smoke.sh y'; do
  c="$(data exposure "$l")"
  check "exposure: refused: ${l//$'\n'/ and }" sh -c "! '$CH' check-data '$c' 2> '$T/data.err' && grep -qF 'distribution/release/exposure' '$T/data.err'"
done
c="$(data exposure '# none')"; check "exposure: a file with no line is valid" "$CH" check-data "$c"
c="$(data known-issues 'openssl 3.5 x')"
check "known-issues: an unknown component is refused" sh -c "! '$CH' check-data '$c' 2> '$T/data.err' && grep -qF 'known-issues' '$T/data.err'"
git checkout -q side

# chart-only.sh: what may change between the release whose images a chart-only release ships and its commit
CO="$HERE/chart-only.sh"
check "chart-only: 16 to 17 changed a VEX file and nothing else: allowed" "$CO" "$A" "$B"
git checkout -q -b co "$B"; mkdir -p charts/ingress-nginx/templates distribution/chart docs rootfs/etc/nginx/lua/test internal
echo 1 > charts/ingress-nginx/values.yaml; echo 1 > distribution/chart/overlay.yaml; echo 1 > docs/x.md
echo 1 > internal/a_test.go; echo 1 > distribution/smoke/kind-smoke.sh
git add -A; git commit -qm "chart, docs and tests"; CC="$(git rev-parse HEAD)"
check "chart-only: the chart, its overlay, docs, a Go test and the smoke test: allowed" "$CO" "$B" "$CC"
git checkout -q -b co-lua; echo 1 > rootfs/etc/nginx/lua/test/x_test.lua; echo 1 > rootfs/README.md; git add -A
git commit -qm "a Lua test and a README in the image's context"
check "chart-only: a Lua test and a README under rootfs/ (copied into the image): refused" sh -c "
  ! '$CO' '$B' HEAD 2> '$T/co.err' && grep -qx '  rootfs/etc/nginx/lua/test/x_test.lua' '$T/co.err' &&
  grep -qx '  rootfs/README.md' '$T/co.err'"
git checkout -q co
echo 1 > internal/a.go; git add -A; git commit -qm "code" -m "Xbp-Fixes: CVE-2026-50003"; git revert --no-edit HEAD >/dev/null
check "chart-only: code changed and reverted since: refused (the notes would list the change and its fix)" sh -c "
  ! '$CO' '$B' HEAD 2> '$T/co.err' && grep -qx '  internal/a.go' '$T/co.err' && grep -qF '1 file(s) since' '$T/co.err'"
mkdir -p rootfs/etc/nginx/lua; echo 2 > internal/a.go; echo 1 > rootfs/etc/nginx/lua/x.lua; echo 1 > go.mod
git add -A; git commit -qm "code again"
check "chart-only: code, Lua and go.mod changed since: refused, each file named once" sh -c "
  ! '$CO' '$B' HEAD 2> '$T/co.err' && grep -qx '  internal/a.go' '$T/co.err' && grep -qx '  rootfs/etc/nginx/lua/x.lua' '$T/co.err' &&
  grep -qx '  go.mod' '$T/co.err' && grep -qF '3 file(s) since' '$T/co.err' && ! grep -q 'charts/' '$T/co.err'"
check "chart-only: a commit that does not descend from the images' release: refused" sh -c "
  ! '$CO' '$S' '$CC' 2> '$T/co.err' && grep -qF 'does not descend from' '$T/co.err'"
mkdir -p "$T/shim"; printf '#!/bin/sh\n[ "$1" = log ] && exit 128\nexec %s "$@"\n' "$(command -v git)" > "$T/shim/git"
chmod +x "$T/shim/git"
check "chart-only: a git log that fails refuses" sh -c "! PATH='$T/shim':\$PATH '$CO' '$B' '$CC' 2> '$T/co.err' && grep -qF 'git log' '$T/co.err'"
check "chart-only: usage" sh -c "'$CO' '$B' > /dev/null 2>&1; [ \$? = 2 ]"
git checkout -q side

# the OpenVEX document of 17 (openvex.py) from the changes, the accepted findings and their justifications
cat > "$T/cu.sh" <<'CU'
OSV_ACCEPTED="
google/brotli CVE-2026-111497 decoder bug; only the encoder is compiled in — 2026-11-04
"
ADV_ACCEPTED="
owasp-modsecurity/ModSecurity GHSA-5pww-8rfg-9crf filename* not inspected: rule 449001 blocks it — 2026-12-10
"
CU
printf 'CVE-2026-111497 vulnerable_code_not_present\nGHSA-5pww-8rfg-9crf inline_mitigations_already_exist\n' > "$T/just"
SOURCE_DATE_EPOCH=1797000000 python3 -I "$HERE/openvex.py" "$T/rec-notes.json" 17 "$T/c17.json" ghcr.io/x/ingress-nginx "$T/cu.sh" "$T/just" > "$T/vex.json"
check "OpenVEX: two not_affected with justification and reason, two fixed, on every controller digest" jqe "$T/vex.json" '
  (sorted((s["status"], s["vulnerability"]["name"]) for s in d["statements"]) == [("fixed", "CVE-2026-141128"),
    ("fixed", "GHSA-2c3f-4g5h-6j7m"), ("not_affected", "CVE-2026-111497"), ("not_affected", "GHSA-5pww-8rfg-9crf")]
  and all(len(s["products"]) == 3 for s in d["statements"])
  and [s["impact_statement"] for s in d["statements"] if s["vulnerability"]["name"] == "CVE-2026-111497"] == ["decoder bug; only the encoder is compiled in"]
  and d["timestamp"] == "2026-12-11T14:40:00Z" and d["@context"] == "https://openvex.dev/ns/v0.2.0")'
check "OpenVEX: an accepted finding without a justification is refused" sh -c "
  head -1 '$T/just' > '$T/just1' && ! python3 -I '$HERE/openvex.py' '$T/rec-notes.json' 17 '$T/c17.json' ghcr.io/x/ingress-nginx '$T/cu.sh' '$T/just1' >/dev/null 2>&1"

check "this repository: every finding the daily check accepts has an OpenVEX justification" sh -c "
  python3 -I '$HERE/openvex.py' '$T/rec-notes.json' 17 '$T/c17.json' ghcr.io/x/ingress-nginx >/dev/null"

# this repository's own data files, as committed: valid, and each known issue decided on for the version build.sh
# pins (an update of the component drops its lines or takes them to the new version)
cd "$HERE"
check "check-data: a commit that does not exist is refused" sh -c "
  ! '$CH' check-data 0123456789012345678901234567890123456789 > /dev/null 2> '$T/data.err' && grep -qF 'no commit' '$T/data.err'"
# release.yml checks them before it builds, in the job each mode starts with: the notes are made after publishing
job() { awk -v j="  $1:" '/^  [a-z-]+:$/ {on = ($0 == j)} on' ../../.github/workflows/release.yml; }
for j in upgrade-notes refresh-plan; do
  job "$j" > "$T/job"
  check "release.yml: the job $j checks the data files" grep -qE '^ +(run: )?distribution/release/changes\.py check-data "\$' "$T/job"
done
check "this repository: exposure and known-issues are valid" sh -c "'$CH' check-data HEAD > '$T/data.json'"
pin() { sed -n "s/^export $1=v\{0,1\}//p" ../../images/nginx/rootfs/build.sh; }
# shellcheck disable=SC2016  # the expression is Python
check "  … the known issues name the versions build.sh pins" env "modsecurity=$(pin MODSECURITY_LIB_VERSION)" \
  "crs=$(pin OWASP_MODSECURITY_CRS_VERSION)" "nginx=$(pin NGINX_VERSION)" python3 -I -c '
import json, os, sys
bad = [(k["component"], k["version"], os.environ[k["component"]]) for k in json.load(open(sys.argv[1]))["known_issues"]
       if k["version"] != os.environ[k["component"]]]
print(*(f"distribution/release/known-issues: {c} {v}, but build.sh pins {p}: still there? then name {p}, else drop it" for c, v, p in bad), sep="\n")
sys.exit(1 if bad else 0)' "$T/data.json"

echo "$pass of $((pass + fail)) cases pass"
[ "$fail" = 0 ]
exit
}
