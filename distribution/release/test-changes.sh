#!/usr/bin/env bash
# Tests of changes.py and the sections release-notes.py makes of it, in a throwaway repository with a bare
# remote and releases reserved and published by revision.sh:
#   - the first release (16): no previous release, no commits listed;
#   - 17 after three commits: previous 16, the CVE and GHSA ids with their commits, the Xbp-Compat note, the
#     Kubernetes versions of the kind node images; the notes' Compatibility and Security fixes sections;
#   - 18, a refresh of 17's source: no commits;
#   - 19 on a branch from 16's source: previous 16 (17 and 18 are not its ancestors), its own commit only;
#   - 21 after 20, which was reserved but never published: previous 19, not 20;
#   - 22, a chart-only release of 18's images (17's build, refreshed): only the commits that change the chart,
#     only the ids and fixes of those that change nothing else (also in its OpenVEX); 23, the next build: the
#     other commits since 17 too, with their fixes and ids, not the chart-only commit or its fix again;
#     24, a refresh of 23: nothing; 25, chart-only again (24's images), then 26, a build of 25's own commit: the
#     code commit 25 did not ship.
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
# shellcheck disable=SC2317  # called through command substitution
digest() { python3 -I -c 'import hashlib, sys; print("sha256:" + hashlib.sha256(sys.argv[1].encode()).hexdigest())' "$1"; }
record() { # COMMIT KIND [INDEX_DIGEST] -> a release record file; a build's and a refresh's image digest are their
  # own ("COMMIT KIND"), a refresh refreshes the build of its commit, a chart-only release names the images it ships
  local f; f="$(mktemp -p "$T" rec-XXXXXX.json)"
  python3 -I - "$1" "$2" "${3:-$(digest "$1 $2")}" "$(digest "$1 build")" > "$f" <<'PY'
import json, sys
d = "sha256:" + "a" * 64
r = {"kind": sys.argv[2], "source_commit": sys.argv[1], "controller_version": "v1.15.19",
     "index_digest": sys.argv[3], "platform_digests": {"amd64": d, "arm64": d}, "chart_input_hash": "0123abcd",
     "certgen": {"index_digest": d, "published_by_this_release": False},
     "gate_run_url": "https://github.com/example/runs/1", "gate_attestation_digest": d}
if sys.argv[2] == "refresh":
    r.update({"refresh_of": sys.argv[4], "guard_verdict": "pass", "dbip": {"release": "2026-12", "sha256": "c" * 64},
              "apk_set_digests": {"amd64": d, "arm64": d}})
print(json.dumps(r))
PY
  echo "$f"
}
release() { # COMMIT KIND [publish [INDEX_DIGEST]]: reserve the next N for COMMIT (and publish it); prints N
  local n; n="$("$REV" reserve "$R" "$1" "$(record "$1" "$2" "${4:-}")")"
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
git commit -q --allow-empty -m "feat: a changed default" -m "Body." -m "Xbp-Patch: 0021
Xbp-Compat: the default of some-setting is now off; set it to keep the old behaviour"
B="$(git rev-parse HEAD)"; git push -q "$R" main
[ "$(release "$B" build publish)" = 17 ]
"$CH" "$R" 17 > "$T/c17.json"
check "17: previous 16, four commits" jqe "$T/c17.json" 'd["previous"]["n"] == 16 and d["commits"] == 4'
check "17: fixed by the trailer and by the file, not what is only named or outside the range" jqe "$T/c17.json" '
  {f["id"]: len(f["commits"]) for f in d["fixed"]} == {"CVE-2026-141128": 1, "GHSA-2c3f-4g5h-6j7m": 1}'
check "17: the CVE and GHSA ids, each with the commits naming it" jqe "$T/c17.json" '
  {s["id"]: len(s["commits"]) for s in d["security"]} == {"CVE-2026-137663": 1, "CVE-2026-141128": 2, "GHSA-2c3f-4g5h-6j7m": 1}'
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
print(json.dumps(r))
PY
python3 -I "$NOTES" "$T/rec-notes.json" 17 4.15.7017 "$z" ghcr.io/x/ingress-nginx ghcr.io/x/charts "$T/c17.json" > "$T/notes17.md"
check "17's notes: Compatibility with the Kubernetes versions" grep -qF 'Tested in kind on Kubernetes 1.35 and 1.37' "$T/notes17.md"
check "17's notes: the upgrade note" grep -qF -- '- the default of some-setting is now off' "$T/notes17.md"
check "17's notes: Security fixes lists the three ids" sh -c "grep -c -E '^- (CVE|GHSA)-' '$T/notes17.md' | grep -qx 3"
check "17's notes render with the sections in order" python3 -I -c '
import sys
s = open(sys.argv[1]).read()
i = [s.index(h) for h in ("## Contents", "## Compatibility", "## Security fixes", "## Gate")]
sys.exit(0 if i == sorted(i) else 1)' "$T/notes17.md"
check "the notes without CHANGES have neither section" sh -c "
  python3 -I '$NOTES' '$T/rec-notes.json' 17 4.15.7017 '$z' ghcr.io/x/ingress-nginx ghcr.io/x/charts |
  grep -qE '^## (Compatibility|Security fixes)' && exit 1 || exit 0"

# a refresh's Trivy reports: the fixable HIGH/CRITICAL findings outside the OS packages are Known issues, once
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
check "a refresh's notes: the Go finding as a Known issue, once across platforms" sh -c "
  grep -c 'CVE-2026-85280' '$T/notes-known.md' | grep -qx 1 &&
  grep -qF -- '- HIGH CVE-2026-85280: github.com/go-openapi/swag/yamlutils v0.25.5, fixed in 0.27.1 (nginx-ingress-controller)' '$T/notes-known.md'"
check "  … not the OS package finding, the LOW one or the unfixed one" sh -c "
  ! grep -qE 'CVE-2026-(1|2|3)[^0-9]' '$T/notes-known.md'"
check "  … before the Gate; the notes without reports have no Known issues" sh -c "
  python3 -I -c 'import sys; s = open(sys.argv[1]).read(); sys.exit(0 if s.index(\"## Known issues\") < s.index(\"## Gate\") else 1)' '$T/notes-known.md' &&
  ! grep -q '## Known issues' '$T/notes17.md'"

[ "$(release "$B" refresh publish)" = 18 ]
"$CH" "$R" 18 > "$T/c18.json"
check "18, a refresh of 17's source: previous 17, no commits" jqe "$T/c18.json" 'd["previous"]["n"] == 17 and d["commits"] == 0'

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

# a chart-only release and the builds after it, on main after 17 (18 refreshed its images)
git checkout -q main; mkdir -p internal charts/ingress-nginx distribution/chart
echo 1 > internal/code.go; git add internal
git commit -q -m "fix(controller): code" -m "Fixes CVE-2026-50001." -m "Xbp-Fixes: CVE-2026-50001
Xbp-Compat: the controller now refuses X"
CODE="$(git rev-parse HEAD)"
echo 1 > charts/ingress-nginx/values.yaml; git add charts
git commit -q -m "feat(chart): a value" -m "Hardens it, see GHSA-2222-3333-4444." -m "Xbp-Fixes: GHSA-2222-3333-4444
Xbp-Compat: the chart's value is now 1"
VALUE="$(git rev-parse HEAD)"
echo 1 > distribution/chart/multiplier; echo 2 > internal/code.go; git add -A
git commit -q -m "fix: chart and code" -m "Xbp-Fixes: CVE-2026-50002"
BOTH="$(git rev-parse HEAD)"; git push -q "$R" main
[ "$(release "$BOTH" chart-only publish "$(digest "$B refresh")")" = 22 ]
"$CH" "$R" 22 > "$T/c22.json"
check "22, chart-only of 18's images: previous 18, the images 17's build's, unchanged" jqe "$T/c22.json" '
  d["previous"]["n"] == 18 and d["images"]["of"]["n"] == 17 and d["images"]["since"]["n"] == 17'
check "22: only the two commits that change the chart, the note the chart commit's" jqe "$T/c22.json" "(
  d['commits'] == 2 and [u['commit'] for u in d['upgrade_notes']] == ['$VALUE'])"
check "22: the chart's note; the id and fix of the commit that changes only the chart, not the mixed one's" jqe "$T/c22.json" '(
  [u["note"] for u in d["upgrade_notes"]] == ["the chart'"'"'s value is now 1"]
  and [f["id"] for f in d["fixed"]] == ["GHSA-2222-3333-4444"] and [s["id"] for s in d["security"]] == ["GHSA-2222-3333-4444"])'
python3 -I "$NOTES" "$T/rec-notes.json" 22 4.15.7022 "$z" ghcr.io/x/ingress-nginx ghcr.io/x/charts "$T/c22.json" > "$T/notes22.md"
check "22's notes: the images are 17's, the other commits come with the next build" grep -qF \
  "The controller images are those of release 17, unchanged: the changes listed are the chart's; the other commits since release 18 come with the next build." "$T/notes22.md"

git commit -q --allow-empty -m "fix: later"; LATER="$(git rev-parse HEAD)"; git push -q "$R" main
[ "$(release "$LATER" build publish)" = 23 ]
"$CH" "$R" 23 > "$T/c23.json"
check "23, the next build: previous 22, its images new since 17's build" jqe "$T/c23.json" '
  d["previous"]["n"] == 22 and d["images"]["of"]["n"] == 23 and d["images"]["since"]["n"] == 17'
check "23: the code and mixed commits 22 did not ship and its own, not the chart-only one" jqe "$T/c23.json" "
  d['commits'] == 3 and [u['commit'] for u in d['upgrade_notes']] == ['$CODE']"
check "23: the fixes and ids of the commits its images bring, not the chart-only commit's (22's)" jqe "$T/c23.json" '(
  {f["id"]: len(f["commits"]) for f in d["fixed"]} == {"CVE-2026-50001": 1, "CVE-2026-50002": 1}
  and [s["id"] for s in d["security"]] == ["CVE-2026-50001", "CVE-2026-50002"])'
python3 -I "$NOTES" "$T/rec-notes.json" 23 4.15.7023 "$z" ghcr.io/x/ingress-nginx ghcr.io/x/charts "$T/c23.json" > "$T/notes23.md"
check "23's notes: which images 22 shipped, since when each part is listed" grep -qF \
  "Release 22 shipped the controller images of release 17: the changes listed are the chart's since release 22 and the images' since release 17." "$T/notes23.md"

[ "$(release "$LATER" refresh publish)" = 24 ]
"$CH" "$R" 24 > "$T/c24.json"
check "24, a refresh of 23: no commits, no images part" jqe "$T/c24.json" 'd["previous"]["n"] == 23 and d["commits"] == 0 and "images" not in d'

echo 3 > internal/code.go; git add internal; git commit -q -m "fix: again" -m "Xbp-Compat: the controller now refuses Y"
AGAIN="$(git rev-parse HEAD)"
echo 2 > charts/ingress-nginx/values.yaml; git add charts; git commit -q -m "feat(chart): again" -m "Xbp-Compat: the value is now 2"
CHART2="$(git rev-parse HEAD)"; git push -q "$R" main
[ "$(release "$CHART2" chart-only publish "$(digest "$LATER refresh")")" = 25 ]
"$CH" "$R" 25 > "$T/c25.json"
check "25, chart-only of 24's images (23's build, refreshed): its chart commit only" jqe "$T/c25.json" "(
  d['images']['of']['n'] == 23 and d['images']['since']['n'] == 23 and d['commits'] == 1
  and [u['commit'] for u in d['upgrade_notes']] == ['$CHART2'])"
[ "$(release "$CHART2" build publish)" = 26 ]
"$CH" "$R" 26 > "$T/c26.json"
check "26, a build of 25's commit: previous 25, the code commit 25 did not ship" jqe "$T/c26.json" "(
  d['previous']['n'] == 25 and d['images']['since']['n'] == 23 and d['commits'] == 1
  and [u['commit'] for u in d['upgrade_notes']] == ['$AGAIN'])"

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

SOURCE_DATE_EPOCH=1797000000 python3 -I "$HERE/openvex.py" "$T/rec-notes.json" 22 "$T/c22.json" ghcr.io/x/ingress-nginx "$T/cu.sh" "$T/just" > "$T/vex22.json"
check "OpenVEX of 22, chart-only: fixed only what the commit that changes only the chart fixes" jqe "$T/vex22.json" '
  [s["vulnerability"]["name"] for s in d["statements"] if s["status"] == "fixed"] == ["GHSA-2222-3333-4444"]'

check "this repository: every finding the daily check accepts has an OpenVEX justification" sh -c "
  python3 -I '$HERE/openvex.py' '$T/rec-notes.json' 17 '$T/c17.json' ghcr.io/x/ingress-nginx >/dev/null"

echo "$pass of $((pass + fail)) cases pass"
[ "$fail" = 0 ]
exit
}
