#!/usr/bin/env python3
"""The release manifest of release N: a GitHub Release asset (release-<N>.json), signed keyless next to it
(release-<N>.json.sigstore.json, github-release.sh).

  manifest.py RECORD N TAG CHART_VERSION CHART_DIGEST PUBLIC CHARTS > release-<N>.json

Everything a consumer pins or checks, in one signed file: the public references of the controller, the nginx
base and certgen with their index and per-platform digests, the chart (version and digest), the source
commit, the component versions, the gate (run, checks, attestation digest) and the release record itself
(the annotation of xbp-rev/<N>). PUBLIC is the image packages' path (ghcr.io/xbp-europe/ingress-nginx),
CHARTS the chart repository's (ghcr.io/xbp-europe/charts). Exit 0 ok, 1 an invalid record, 2 usage.
"""
import json
import re
import sys

DIGEST = re.compile(r"^sha256:[0-9a-f]{64}$")


def main(argv):
    if len(argv) != 8 or not argv[2].isdigit():
        print(__doc__, file=sys.stderr)
        return 2
    r = json.load(open(argv[1], encoding="utf-8"))
    n, tag, chart_version, chart_digest, public, charts = argv[2:]
    v, cg = r["controller_version"], r["certgen"]

    def image(name, image_tag, part):
        digests = [part["index_digest"], *part["platform_digests"].values()]
        if not all(DIGEST.match(d) for d in digests):
            sys.exit(f"the record's {name} digests are not all sha256 digests: {digests}")
        return {"reference": f"{public}/{name}:{image_tag}", "index_digest": part["index_digest"],
                "platform_digests": part["platform_digests"]}

    if not DIGEST.match(chart_digest):
        sys.exit(f"CHART_DIGEST is no sha256 digest: {chart_digest}")
    manifest = {
        "schema": "https://github.com/XBP-Europe/ingress-nginx/blob/main/distribution/release/manifest.py v1",
        "release": int(n),
        "tag": tag,
        "kind": r.get("kind"),
        "source_commit": r["source_commit"],
        "controller_version": v,
        "build_tag": r["build_tag"],
        "images": {
            "controller": image("controller", f"{v}-xbp.{n}", r),
            "nginx": image("nginx", f"{r['base']['version']}-xbp.{n}", r["base"]),
            "kube-webhook-certgen": dict(image("kube-webhook-certgen", cg["tag"], cg),
                                         published_by_this_release=cg["published_by_this_release"]),
        },
        "chart": {"reference": f"oci://{charts}/ingress-nginx", "version": chart_version, "digest": chart_digest},
        "versions": r.get("versions", {}),
        "go_image": r.get("go_image"),
        "geoip": r.get("geoip"),
        "gate": {"run": r.get("gate_run_url"), "checks": r.get("gate_checks", []),
                 "attestation_digest": r.get("gate_attestation_digest")},
        "record": r,
    }
    json.dump(manifest, sys.stdout, indent=2, sort_keys=True)
    print()
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
