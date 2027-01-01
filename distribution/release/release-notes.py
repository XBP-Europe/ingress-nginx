#!/usr/bin/env python3
"""The GitHub Release notes of release N (plan §7 step 5), from its release record and published chart.

  release-notes.py RECORD N CHART_VERSION CHART_DIGEST PUBLIC CHARTS [CHANGES [TRIVY_REPORT...]] > notes.md

PUBLIC is the image packages' path (ghcr.io/xbp-europe/ingress-nginx), CHARTS the chart repository's
(ghcr.io/xbp-europe/charts). CHANGES (changes.py) adds the sections "Changes" (the commits since the previous
release, CI, chore and test commits as a count), "Compatibility" (the Kubernetes versions
tested, the upgrade notes), "Security fixes" (the CVE and GHSA ids the commits since the previous release
name, and whether each could be used against the controller) and the known issues of the components. TRIVY_REPORTs (a build's or a refresh's, one per platform) add "Known issues": the fixable HIGH and CRITICAL
findings left in the OS packages (a fix the distribution has not published for that architecture yet) and in
the binaries (a refresh keeps them; a build's gate fails on any). Reads GITHUB_SERVER_URL and GITHUB_REPOSITORY. Exit 0 ok, 2 usage.
"""
import json
import os
import re
import sys


def main(argv):
    if len(argv) < 7:
        print(__doc__, file=sys.stderr)
        return 2
    r = json.load(open(argv[1], encoding="utf-8"))
    n, chart_version, chart_digest, public, charts = argv[2:7]
    changes = json.load(open(argv[7], encoding="utf-8")) if len(argv) >= 8 else None
    known = known_findings(argv[8:])
    repo = f"{os.environ.get('GITHUB_SERVER_URL', 'https://github.com')}/{os.environ.get('GITHUB_REPOSITORY', 'XBP-Europe/ingress-nginx')}"
    v, c = r["controller_version"], r["source_commit"]
    ver = r.get("versions", {})
    cg = r["certgen"]
    signer = f"{repo}/.github/workflows/release.yml@refs/heads/<branch>"
    rows = [
        ("controller", f"{public}/controller:{v}-xbp.{n}", r["index_digest"], r["platform_digests"]),
        ("nginx base", f"{public}/nginx:{r['base']['version']}-xbp.{n}", r["base"]["index_digest"], r["base"]["platform_digests"]),
        ("kube-webhook-certgen" + ("" if cg["published_by_this_release"] else " (unchanged, reused)"),
         f"{public}/kube-webhook-certgen:{cg['tag']}", cg["index_digest"], cg["platform_digests"]),
    ]
    out = [f"Release {n} of the XBP Europe distribution of ingress-nginx: controller **{v}-xbp.{n}**, "
           f"chart **{chart_version}**.", ""]
    out += ["## Images", "", "| image | reference | index | amd64 | arm64 |", "|---|---|---|---|---|"]
    for name, ref, idx, plat in rows:
        out.append(f"| {name} | `{ref}` | `{idx}` | `{plat.get('amd64', '-')}` | `{plat.get('arm64', '-')}` |")
    out += ["", f"The moving tag `{public}/controller:{v}` follows the newest release of {v}.", "",
            "## Helm chart", "",
            f"`oci://{charts}/ingress-nginx`, version `{chart_version}` (digest `{chart_digest}`). It pins the controller "
            "and certgen above by digest.", "", "```sh",
            f"helm upgrade --install ingress-nginx oci://{charts}/ingress-nginx --version {chart_version} "
            "--namespace ingress-nginx --create-namespace", "```", "",
            "## Contents", "",
            f"- Source: [`{c[:12]}`]({repo}/commit/{c}), controller {v}; the controller reports `{r['build_tag']}`.",
            # crs: in the build records since release 25 (a refresh keeps its build's versions)
            f"- nginx {ver.get('nginx', '?')}, libmodsecurity {ver.get('modsecurity', '?')}"
            + (f", OWASP CRS {ver['crs']}" if ver.get("crs") else "") + f", Go {ver.get('go', '?')}.",
            f"- GeoIP: DB-IP IP to Country Lite {r['geoip']['release']} (CC BY 4.0, https://db-ip.com)."
            if r.get("geoip") else "- No GeoIP database.",
            ""]
    if changes is not None:
        out += changes_list(changes, r, repo)
        out += changes_sections(changes, repo)
    out += known_section(known, (changes or {}).get("known_issues") or [])
    out += ["## Gate", ""]
    out += [f"- {name}: passed" for name in r.get("gate_checks", [])]
    out += ["", f"Run: {r['gate_run_url']}; gate attestation `{r['gate_attestation_digest']}` on the controller index.", "",
            "## Verify", "",
            "Signatures, SBOMs (CycloneDX), provenance (SLSA v1) and the gate attestation are keyless, signed by this "
            "repository's release workflow:", "", "```sh",
            f"cosign verify {public}/controller@{r['index_digest']} \\",
            f"  --certificate-identity-regexp '^{repo}/\\.github/workflows/release\\.yml@refs/heads/(main|release-v[0-9.]+)$' \\",
            "  --certificate-oidc-issuer https://token.actions.githubusercontent.com",
            f"cosign verify-attestation --type slsaprovenance1 {public}/controller@{r['platform_digests'].get('amd64', r['index_digest'])} \\",
            f"  --certificate-identity-regexp '^{repo}/\\.github/workflows/release\\.yml@refs/heads/(main|release-v[0-9.]+)$' \\",
            "  --certificate-oidc-issuer https://token.actions.githubusercontent.com", "```", "",
            f"Signer: `{signer}`. The release record is the annotation of the git tag `xbp-rev/{n}`.", "",
            "## Release manifest", "",
            f"`release-{n}.json`, this release's asset, lists every digest above, the chart, the gate and the release "
            f"record; `release-{n}.json.sigstore.json` is its keyless signature by the release workflow:",
            "", "```sh",
            f"cosign verify-blob --bundle release-{n}.json.sigstore.json \\",
            f"  --certificate-identity-regexp '^{repo}/\\.github/workflows/release\\.yml@refs/heads/(main|release-v[0-9.]+)$' \\",
            f"  --certificate-oidc-issuer https://token.actions.githubusercontent.com release-{n}.json",
            "```", "",
            f"When the repository's immutable releases are on, GitHub attests this release too: "
            f"`gh release verify controller-{v}-xbp.{n} -R {repo.split('/', 3)[-1]}`.", "",
            "## OpenVEX", "",
            f"`vex-{n}.json`, this release's asset and an attestation on the controller index (OpenVEX v0.2.0): the "
            "vulnerabilities the controller is not affected by, with the reason, and those this release fixed. "
            "Trivy reads the attestation:", "", "```sh",
            f"trivy image --vex oci {public}/controller@{r['index_digest']}", "```"]
    print("\n".join(out))
    return 0


def report_arch(path, report):
    """The architecture a Trivy report is about: its image's, else one named in its path (build-arm64/...)."""
    arch = ((report.get("Metadata") or {}).get("ImageConfig") or {}).get("architecture", "")
    if not arch:
        m = re.search(r"(amd64|arm64)", path)
        arch = m.group(1) if m else "?"
    return arch


def known_findings(reports):
    """The fixable HIGH/CRITICAL findings of Trivy reports (a build's or a refresh's, one per platform), once each:
    in the OS packages, where every build and refresh installs the newest package, a fix that is still missing is
    one the distribution has not published for that architecture yet (2026-12: Alpine's aarch64 builders stalled),
    listed with its architectures; in the binaries, with their targets."""
    found = {}
    for path in reports:
        report = json.load(open(path, encoding="utf-8"))
        arch = report_arch(path, report)
        for res in report.get("Results") or []:
            os_pkg = res.get("Class") == "os-pkgs"
            for v in res.get("Vulnerabilities") or []:
                if v.get("Severity") in ("HIGH", "CRITICAL") and v.get("FixedVersion"):
                    key = ("os" if os_pkg else "bin", v["VulnerabilityID"], v["PkgName"], v.get("InstalledVersion", ""))
                    k = found.setdefault(key, {"kind": key[0], "id": v["VulnerabilityID"], "severity": v["Severity"],
                                               "pkg": v["PkgName"], "installed": v.get("InstalledVersion", ""),
                                               "fixed": v["FixedVersion"], "where": set()})
                    k["where"].add(arch if os_pkg else res.get("Target", "?"))
    return [found[k] for k in sorted(found)]


def known_section(known, components=()):
    """The Known issues section: those of the components (changes.py), then the Trivy reports' findings."""
    if not known and not components:
        return []
    out = ["## Known issues", ""]
    if components:
        names = {"modsecurity": "libmodsecurity", "crs": "OWASP CRS", "nginx": "nginx"}
        out += ["In the components, each reproduced on this distribution's image:", ""]
        out += [f"- {names[k['component']]} {k['version']}: {k['text']}" for k in components]
        out += [""]
    os_ = [k for k in known if k["kind"] == "os"]
    bins = [k for k in known if k["kind"] == "bin"]
    if os_:
        out += ["In OS packages whose fix the distribution has not published for these architectures yet (the build "
                "installs the newest package there is); an OS refresh brings it once it is out:", ""]
        out += [f"- {k['severity']} {k['id']}: {k['pkg']} {k['installed']}, fixed in {k['fixed']} "
                f"({', '.join(sorted(k['where']))})" for k in os_]
        out += [""]
    if bins:
        out += ["In the binaries (an OS refresh keeps them unchanged; the next build fixes them):", ""]
        out += [f"- {k['severity']} {k['id']}: {k['pkg']} {k['installed']}, fixed in {k['fixed']} "
                f"({', '.join(sorted(k['where']))})" for k in bins]
        out += [""]
    return out


# commits a release reader needs no line for: summarised with a link to all of them
QUIET_TYPES = {"ci", "chore", "test", "tests", "style"}
COMMIT_TYPE = re.compile(r"^([a-z]+)(\([^)]*\))?!?:")


def changes_list(ch, r, repo):
    """The Changes section: every commit since the previous release, the CI, chore and test ones as a count."""
    prev = ch.get("previous")
    if prev is None:
        return []
    out = ["## Changes", ""]
    commits = ch.get("changes")
    if commits is None:   # a changes.json from before the list existed
        return []
    if not commits:
        if r.get("refresh_of"):
            out += [f"No source change since release {prev['n']}: this OS refresh rebuilds release {prev['n']}'s images "
                    "with the newest Alpine packages and GeoIP database.", ""]
        else:
            out += [f"No source change since release {prev['n']}.", ""]
        return out
    listed, quiet = [], 0
    for c in commits:
        m = COMMIT_TYPE.match(c["subject"])
        if m and m.group(1) in QUIET_TYPES:
            quiet += 1
        else:
            listed.append(c)
    compare = f"{repo}/compare/{prev['source_commit'][:12]}...{r['source_commit'][:12]}"
    out += [f"Since release {prev['n']} ([all {len(commits)} commits]({compare})):", ""]
    out += [f"- {c['subject']} ([`{c['commit'][:12]}`]({repo}/commit/{c['commit']}))" for c in listed]
    if quiet:
        out += [f"- and {quiet} commit(s) to CI, tooling and tests"]
    return out + [""]


def exposure_clause(s, ch, repo):
    """"; not reachable: ... (test)" for an id of the Security fixes section, from changes.py's "exposure"."""
    e = s.get("exposure")
    if not e:
        return ""
    if e["class"] == "unknown":
        return " Exposure: unknown, not tested by us."
    what = {"reachable": "reachable in the default configuration:", "needs": "needs", "not-reachable": "not reachable:"}[e["class"]]
    return f" Exposure: {what} {e['text']} ([evidence]({repo}/blob/{ch['source_commit']}/{e['evidence']}))."


def changes_sections(ch, repo):
    """The Compatibility and Security fixes sections from changes.py's JSON."""
    prev = ch.get("previous")
    since = f"since release {prev['n']}" if prev else ""
    k8s = ch.get("kubernetes") or []
    out = ["## Compatibility", ""]
    if k8s:
        out.append(f"Tested in kind on Kubernetes {', '.join(k8s[:-1]) + ' and ' + k8s[-1] if len(k8s) > 1 else k8s[0]}; "
                   "the chart needs Helm 3.")
    rebase = (prev or {}).get("rebase")
    if rebase:
        out += ["", f"Rebased since release {prev['n']}, from {rebase['from']} onto {rebase['to']}: the upstream changes are "
                    f"[{rebase['from']}...{rebase['to']}]({repo}/compare/{rebase['from']}...{rebase['to']}); this release's own "
                    "changes are those whose patch is new."]
    notes = ch.get("upgrade_notes") or []
    if notes:
        out += ["", f"Upgrade notes {since}:".replace("  ", " "), ""]
        out += [f"- {x['note']} ([`{x['commit'][:12]}`]({repo}/commit/{x['commit']}))" for x in notes]
    elif prev is None:
        out += ["", "The first release of this distribution: no earlier release to compare with."]
    elif ch.get("commits", 0) == 0 and not rebase:
        out += ["", f"The same source as release {prev['n']}: nothing to act on when upgrading from it."]
    else:
        out += ["", f"No change {since} needs action when upgrading."]
    out += ["", "## Security fixes", ""]
    sec = ch.get("security") or []
    if sec:
        out += [f"The commits {since} name:", ""]
        for s in sec:
            refs = ", ".join(f"[`{c['commit'][:12]}`]({repo}/commit/{c['commit']}) {c['subject']}" for c in s["commits"])
            clause = exposure_clause(s, ch, repo)
            out.append(f"- {s['id']}: {refs}{'.' + clause if clause else ''}")
    elif prev is None:
        out.append("The first release: see the commit messages for what it fixes.")
    elif ch.get("commits", 0) == 0 and not rebase:
        out.append(f"No source change {since}; an OS refresh fixes what its Alpine package updates fix.")
    else:
        out.append(f"None named in the commits {since}.")
    out.append("")
    return out


if __name__ == "__main__":
    sys.exit(main(sys.argv))
