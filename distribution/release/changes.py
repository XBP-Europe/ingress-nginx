#!/usr/bin/env python3
"""What changed in release N since the previous release, for its notes (release-notes.py): the security fixes
named in the commit messages, the upgrade notes, and the Kubernetes versions the release was tested on.

  changes.py REMOTE N > changes.json

REMOTE is the git remote with the release tags (origin); the checkout needs the history back to the previous
release (fetch-depth 0). The previous release is the published release M < N (revision.sh state) with the
highest number whose source commit is the source commit of N or one of its ancestors; none for the first
release. Between the two source commits:

  - security: every CVE-YYYY-NNNN and GHSA-xxxx-xxxx-xxxx id in a commit message, with the commits naming it;
  - upgrade notes: the commits' "Xbp-Compat:" trailers (a change someone upgrading has to act on);
  - fixed: the ids the commits fix: their "Xbp-Fixes:" trailers, and for commits made before that trailer
    existed, distribution/vex/fixed-before-trailers of the source commit ("<commit> <id>..."); ids a commit
    only names are in security, not here (release/openvex.py makes "fixed" statements of these);
  - kubernetes: the minor versions of the kind node images (kindest/node:vX.Y) the source commit's workflows
    and smoke test run on.

An OS/GeoIP refresh or a chart-only release has the same source commit as its previous release: no commits.
The first release has no previous release ("previous": null) and lists no commits.
Exit 0 ok, 1 an error (no record of N, no git history), 2 usage.
"""
import json
import os
import re
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
SECURITY_ID = re.compile(r"\b(CVE-\d{4}-\d{4,}|GHSA(?:-[23456789cfghjmpqrvwx]{4}){3})\b")
NODE = re.compile(r"kindest/node:v(\d+)\.(\d+)\.\d+")


def git(*args):
    return subprocess.run(["git", *args], check=True, capture_output=True, text=True).stdout


def revision(*args):
    return subprocess.run([os.path.join(HERE, "revision.sh"), *args], check=True, capture_output=True,
                          text=True).stdout


def is_ancestor(a, b):
    return subprocess.run(["git", "merge-base", "--is-ancestor", a, b], capture_output=True).returncode == 0


def main(argv):
    if len(argv) != 3 or not argv[2].isdigit():
        print(__doc__, file=sys.stderr)
        return 2
    remote, n = argv[1], int(argv[2])
    try:
        record = json.loads(revision("record", remote, str(n)))
    except subprocess.CalledProcessError as e:
        sys.exit(f"no record of release {n}: {e.stderr.strip()}")
    src = record["source_commit"]
    tags = git("ls-remote", "--refs", "--tags", remote, "refs/tags/xbp-rev/*")
    earlier = sorted((int(m) for m in re.findall(r"refs/tags/xbp-rev/(\d+)$", tags, re.M) if int(m) < n), reverse=True)
    previous = None
    for m in earlier:
        if revision("state", remote, str(m)).strip() != "published":
            continue
        prev_src = json.loads(revision("record", remote, str(m)))["source_commit"]
        if prev_src == src or is_ancestor(prev_src, src):
            previous = {"n": m, "source_commit": prev_src}
            break

    commits, security, compat, fixed = [], {}, [], {}
    # the first release has no previous one: its notes do not list the whole history
    if previous is not None and previous["source_commit"] != src:
        rng = f"{previous['source_commit']}..{src}"
        # one record per commit: hash, subject, Xbp-Compat and Xbp-Fixes trailers, body (NUL- and RS-separated)
        out = git("log", "--no-merges", "--format=%H%x00%s%x00%(trailers:key=Xbp-Compat,valueonly,separator=%x1f)"
                  "%x00%(trailers:key=Xbp-Fixes,valueonly,separator=%x1f)%x00%B%x1e", rng)
        for rec in out.split("\x1e"):
            rec = rec.strip("\n")
            if not rec:
                continue
            h, subject, trailers, fixes, body = rec.split("\x00", 4)
            for fid in SECURITY_ID.findall(fixes):
                fixed.setdefault(fid, []).append(h)
            commits.append({"commit": h, "subject": subject})
            for sid in sorted(set(SECURITY_ID.findall(body))):
                security.setdefault(sid, []).append({"commit": h, "subject": subject})
            compat += [{"commit": h, "subject": subject, "note": t.strip()} for t in trailers.split("\x1f") if t.strip()]

        try:   # fixes made before the Xbp-Fixes trailer
            before = git("show", f"{src}:distribution/vex/fixed-before-trailers")
        except subprocess.CalledProcessError:
            before = ""
        in_range = {c["commit"] for c in commits}
        for line in before.splitlines():
            parts = line.split()
            if not parts or line.lstrip().startswith("#"):
                continue
            if parts[0] in in_range:
                for fid in parts[1:]:
                    if SECURITY_ID.fullmatch(fid) and parts[0] not in fixed.get(fid, []):
                        fixed.setdefault(fid, []).append(parts[0])

    versions = set()
    for path in (".github/workflows", "distribution/smoke"):
        try:
            text = git("grep", "-h", "-o", "-E", r"kindest/node:v[0-9]+\.[0-9]+\.[0-9]+", src, "--", path)
        except subprocess.CalledProcessError:
            text = ""
        versions.update((int(a), int(b)) for a, b in NODE.findall(text))
    print(json.dumps({
        "release": n,
        "source_commit": src,
        "previous": previous,
        "commits": len(commits),
        "security": [{"id": k, "commits": v} for k, v in sorted(security.items())],
        "upgrade_notes": compat,
        "fixed": [{"id": k, "commits": v} for k, v in sorted(fixed.items())],
        "kubernetes": [f"{a}.{b}" for a, b in sorted(versions)],
    }, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
