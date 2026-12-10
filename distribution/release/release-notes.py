#!/usr/bin/env python3
"""The GitHub Release notes of release N (plan §7 step 5), from its release record and published chart.

  release-notes.py RECORD N CHART_VERSION CHART_DIGEST PUBLIC CHARTS > notes.md

PUBLIC is the image packages' path (ghcr.io/xbp-europe/ingress-nginx), CHARTS the chart repository's
(ghcr.io/xbp-europe/charts). Reads GITHUB_SERVER_URL and GITHUB_REPOSITORY. Exit 0 ok, 2 usage.
"""
import json
import os
import sys


def main(argv):
    if len(argv) != 7:
        print(__doc__, file=sys.stderr)
        return 2
    r = json.load(open(argv[1], encoding="utf-8"))
    n, chart_version, chart_digest, public, charts = argv[2:]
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
            f"- nginx {ver.get('nginx', '?')}, libmodsecurity {ver.get('modsecurity', '?')}, Go {ver.get('go', '?')}.",
            f"- GeoIP: DB-IP IP to Country Lite {r['geoip']['release']} (CC BY 4.0, https://db-ip.com)."
            if r.get("geoip") else "- No GeoIP database.",
            "", "## Gate", ""]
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
            f"`gh release verify controller-{v}-xbp.{n} -R {repo.split('/', 3)[-1]}`."]
    print("\n".join(out))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
