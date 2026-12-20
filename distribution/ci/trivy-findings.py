#!/usr/bin/env python3
"""The fixable HIGH/CRITICAL findings of a published image's Trivy reports, one per platform of its index, for the
daily check (cve-check.sh), one line each:

  trivy-findings.py PLATFORM=REPORT [PLATFORM=REPORT...] > findings

  HIGH CVE-2026-1 busybox 1.38.0-r9 -> 1.38.0-r12 (<target>; a refresh fixes it)              on every platform
  HIGH CVE-2026-1 busybox 1.38.0-r9 -> 1.38.0-r12 (<target>; a refresh fixes it; arm64 only)  on some of them

A finding on every platform keeps the line the check printed when it scanned one platform, so findings already
tracked (track-findings.sh keys them by the line) stay the same findings; one that only some platforms have (an OS
fix the distribution has not published for an architecture yet) names them. PLATFORM is os/arch[/variant]; the
lines are named by arch[/variant]. Findings in the order of the first report that has them. Exit 0 ok, 1 a report
that cannot be read (a check that did not run, not "no findings"), 2 usage.
"""
import json
import sys


def label(platform):
    parts = platform.split("/")
    return "/".join(parts[1:]) if len(parts) > 1 else platform


def main(argv):
    pairs = [a.split("=", 1) for a in argv[1:]]
    if not pairs or any(len(p) != 2 or not p[0] or not p[1] for p in pairs):
        print(__doc__, file=sys.stderr)
        return 2
    found, order = {}, []
    for platform, path in pairs:
        try:
            report = json.load(open(path, encoding="utf-8"))
        except (OSError, ValueError) as e:
            print(f"cannot read the Trivy report {path} ({platform}): {e}", file=sys.stderr)
            return 1
        for r in report.get("Results") or []:
            fix = "a refresh fixes it" if r.get("Class") == "os-pkgs" else "a build fixes it"
            for v in r.get("Vulnerabilities") or []:
                if v.get("Severity") in ("HIGH", "CRITICAL") and v.get("FixedVersion"):
                    key = (v["Severity"], v["VulnerabilityID"], v["PkgName"], v.get("InstalledVersion", ""),
                           v["FixedVersion"], fix)
                    if key not in found:
                        found[key] = {"target": r.get("Target", "?"), "platforms": []}
                        order.append(key)
                    if platform not in found[key]["platforms"]:
                        found[key]["platforms"].append(platform)
    every = [p for p, _ in pairs]
    for key in order:
        sev, vid, pkg, installed, fixed, fix = key
        f = found[key]
        only = "" if all(p in f["platforms"] for p in every) else \
            f"; {', '.join(label(p) for p in f['platforms'])} only"
        print(f"{sev} {vid} {pkg} {installed} -> {fixed} ({f['target']}; {fix}{only})")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
