#!/usr/bin/env python3
"""The OpenVEX document of release N (v0.2.0): what the release's controller image is not affected by, and what
it fixed, for scanners (trivy image --vex …) and readers.

  openvex.py RECORD N CHANGES PUBLIC [CHECK_UPDATES [JUSTIFICATIONS]] > vex.json

RECORD is the release record (revision.sh record), CHANGES changes.py's JSON of release N, PUBLIC the image
packages' path (ghcr.io/xbp-europe/ingress-nginx). The products are the controller's index and platform
digests as pkg:oci purls. The statements:

  - not_affected: every finding the daily check accepts (distribution/check-updates.sh, OSV_ACCEPTED and
    ADV_ACCEPTED: "<repository> <id> <reason> — <date>"), with the justification of distribution/vex/
    justifications (an accepted finding without one is refused), the reason as impact statement and the
    project as subcomponent (pkg:github/<repository>);
  - fixed: the ids changes.py found fixed by the commits the release's images bring ("fixed": Xbp-Fixes:
    trailers and distribution/vex/fixed-before-trailers; in a chart-only release, whose images are an earlier
    release's, only those of the commits that change nothing but the chart).

The timestamp is SOURCE_DATE_EPOCH's, else now. Exit 0 ok, 1 an invalid input, 2 usage.
"""
import datetime
import json
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))
JUSTIFICATIONS = {"component_not_present", "vulnerable_code_not_present", "vulnerable_code_not_in_execute_path",
                  "vulnerable_code_cannot_be_controlled_by_adversary", "inline_mitigations_already_exist"}
DIGEST = re.compile(r"^sha256:([0-9a-f]{64})$")
ID = re.compile(r"^(CVE-\d{4}-\d{4,}|GHSA(-[23456789cfghjmpqrvwx]{4}){3})$")


def accepted(check_updates):
    """(repository, id, reason) of the OSV_ACCEPTED and ADV_ACCEPTED blocks."""
    text = open(check_updates, encoding="utf-8").read()
    out = []
    for name in ("OSV_ACCEPTED", "ADV_ACCEPTED"):
        m = re.search(rf'(?m)^{name}="\n(.*?)^"', text, re.S)
        if not m:
            sys.exit(f"no {name} block in {check_updates}")
        for line in m.group(1).splitlines():
            if not line.strip():
                continue
            repo, vid, reason = line.split(None, 2)
            reason = re.sub(r"\s+—\s+\d{4}-\d{2}-\d{2}.*$", "", reason).replace('\\"', '"').strip()
            out.append((repo, vid, reason))
    return out


def purl(repository, digest, arch=None):
    name = repository.rsplit("/", 1)[1]
    q = f"repository_url={repository}" + (f"&arch={arch}" if arch else "")
    return f"pkg:oci/{name}@{digest.replace(':', '%3A')}?{q}"


def main(argv):
    if len(argv) not in (5, 6, 7) or not argv[2].isdigit():
        print(__doc__, file=sys.stderr)
        return 2
    record = json.load(open(argv[1], encoding="utf-8"))
    n, changes, public = argv[2], json.load(open(argv[3], encoding="utf-8")), argv[4]
    check_updates = argv[5] if len(argv) > 5 else os.path.join(REPO, "distribution", "check-updates.sh")
    just_file = argv[6] if len(argv) > 6 else os.path.join(REPO, "distribution", "vex", "justifications")
    repository = f"{public}/controller"
    digests = [("", record["index_digest"])] + sorted(record["platform_digests"].items())
    if not all(DIGEST.match(d) for _, d in digests):
        sys.exit(f"the record's controller digests are not all sha256 digests: {digests}")
    products = [{"@id": purl(repository, d, a or None)} for a, d in digests]

    just = {}
    for line in open(just_file, encoding="utf-8"):
        if line.strip() and not line.lstrip().startswith("#"):
            vid, j = line.split()[:2]
            if j not in JUSTIFICATIONS:
                sys.exit(f"{just_file}: {vid}: {j} is no OpenVEX justification")
            just[vid] = j
    statements = []
    for repo, vid, reason in accepted(check_updates):
        if vid not in just:
            sys.exit(f"{vid} ({repo}) is accepted in check-updates.sh but has no line in {just_file}")
        statements.append({
            "vulnerability": {"name": vid},
            "products": [dict(p, subcomponents=[{"@id": f"pkg:github/{repo}"}]) for p in products],
            "status": "not_affected",
            "justification": just[vid],
            "impact_statement": reason,
        })
    for f in changes.get("fixed", []):
        if not ID.match(f["id"]):
            sys.exit(f"changes: {f['id']} is no CVE or GHSA id")
        statements.append({
            "vulnerability": {"name": f["id"]},
            "products": products,
            "status": "fixed",
            "status_notes": "fixed by " + ", ".join(c[:12] for c in f["commits"]),
        })
    epoch = os.environ.get("SOURCE_DATE_EPOCH")
    when = datetime.datetime.fromtimestamp(int(epoch), datetime.timezone.utc) if epoch else datetime.datetime.now(datetime.timezone.utc)
    doc = {
        "@context": "https://openvex.dev/ns/v0.2.0",
        "@id": f"https://github.com/XBP-Europe/ingress-nginx/vex/release-{n}",
        "author": "XBP Europe",
        "timestamp": when.strftime("%Y-%m-%dT%H:%M:%SZ"),
        "version": 1,
        "statements": statements,
    }
    json.dump(doc, sys.stdout, indent=2)
    print()
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
