#!/usr/bin/env bash
# Tests of trivy-findings.py, the daily check's findings of a published image from one Trivy report per platform:
#   - a finding on every platform: the line the check printed when it scanned one platform (unchanged keys);
#   - a finding of some platforms (an OS fix not published for arm64 yet): the line names them ("arm64 only");
#   - an OS package finding "a refresh fixes it", a Go binary's "a build fixes it"; LOW and unfixed ones left out;
#   - one platform: every finding without a platform; a report without Results: no line;
#   - a report that cannot be read fails (exit 1), a missing PLATFORM=REPORT is a usage error (exit 2).
#
#   distribution/ci/test-trivy-findings.sh
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
F="$HERE/trivy-findings.py"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
pass=0 fail=0
check() { # name command...
  local name="$1"; shift
  if "$@" > "$T/last" 2>&1; then echo "ok    $name"; pass=$((pass + 1))
  else echo "FAIL  $name"; sed 's/^/        /' "$T/last"; fail=$((fail + 1)); fi
}
python3 -I - "$T" <<'PY'
import json, sys
t = sys.argv[1]
target = "ghcr.example/o/r/controller@sha256:" + "a" * 64 + " (alpine 3.25.0)"
go = {"Target": "nginx-ingress-controller", "Class": "lang-pkgs", "Type": "gobinary", "Vulnerabilities": [
    {"VulnerabilityID": "CVE-2026-10", "PkgName": "golang.org/x/net", "InstalledVersion": "v0.1.0", "FixedVersion": "0.2.0",
     "Severity": "HIGH"},
    {"VulnerabilityID": "CVE-2026-11", "PkgName": "golang.org/x/text", "InstalledVersion": "v0.1.0", "FixedVersion": "0.2.0",
     "Severity": "LOW"},
    {"VulnerabilityID": "CVE-2026-12", "PkgName": "golang.org/x/crypto", "InstalledVersion": "v0.1.0", "Severity": "CRITICAL"}]}
def os_(*vulns):
    return {"Target": target, "Class": "os-pkgs", "Type": "alpine", "Vulnerabilities": list(vulns)}
zlib = {"VulnerabilityID": "CVE-2026-20", "PkgName": "zlib", "InstalledVersion": "1.3", "FixedVersion": "1.3.1", "Severity": "CRITICAL"}
busybox = {"VulnerabilityID": "CVE-2026-124747", "PkgName": "busybox", "InstalledVersion": "1.38.0-r9",
           "FixedVersion": "1.38.0-r12", "Severity": "HIGH"}
json.dump({"Results": [os_(zlib), go]}, open(f"{t}/amd64.json", "w"))
json.dump({"Results": [os_(zlib, busybox), go]}, open(f"{t}/arm64.json", "w"))
json.dump({"ArtifactName": "x"}, open(f"{t}/empty.json", "w"))
open(f"{t}/broken.json", "w").write("{not json")
PY
TGT="ghcr.example/o/r/controller@sha256:$(printf 'a%.0s' $(seq 64)) (alpine 3.25.0)"
python3 -I "$F" linux/amd64="$T/amd64.json" linux/arm64="$T/arm64.json" > "$T/both"
check "a finding on every platform: the one-platform line, unchanged" grep -qxF \
  "CRITICAL CVE-2026-20 zlib 1.3 -> 1.3.1 ($TGT; a refresh fixes it)" "$T/both"
check "  … a Go binary's: a build fixes it" grep -qxF \
  "HIGH CVE-2026-10 golang.org/x/net v0.1.0 -> 0.2.0 (nginx-ingress-controller; a build fixes it)" "$T/both"
check "a finding of arm64 alone names it" grep -qxF \
  "HIGH CVE-2026-124747 busybox 1.38.0-r9 -> 1.38.0-r12 ($TGT; a refresh fixes it; arm64 only)" "$T/both"
check "  … three lines, each once; not the LOW or the unfixed one" sh -c "
  [ \"\$(wc -l < '$T/both')\" -eq 3 ] && ! grep -qE 'CVE-2026-1[12] ' '$T/both'"
check "  … in the order of the first report that has them" sh -c "
  [ \"\$(cut -d' ' -f2 '$T/both' | paste -sd' ')\" = 'CVE-2026-20 CVE-2026-10 CVE-2026-124747' ]"
check "one platform: no platform named" sh -c "
  python3 -I '$F' linux/arm64='$T/arm64.json' | grep -c 'only)' | grep -qx 0"
check "a report without Results: no line" sh -c "
  [ -z \"\$(python3 -I '$F' linux/amd64='$T/empty.json')\" ]"
check "a report that cannot be read fails (exit 1)" sh -c "
  python3 -I '$F' linux/amd64='$T/amd64.json' linux/arm64='$T/broken.json' >/dev/null 2>&1; [ \$? -eq 1 ]"
check "  … as does a missing one" sh -c "
  python3 -I '$F' linux/amd64='$T/missing.json' >/dev/null 2>&1; [ \$? -eq 1 ]"
check "usage: no argument, or one without PLATFORM= (exit 2)" sh -c "
  python3 -I '$F' >/dev/null 2>&1; a=\$?; python3 -I '$F' '$T/amd64.json' >/dev/null 2>&1; b=\$?; [ \$a -eq 2 ] && [ \$b -eq 2 ]"
echo "$pass of $((pass + fail)) cases pass"
[ "$fail" -eq 0 ]
