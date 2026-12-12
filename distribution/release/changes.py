#!/usr/bin/env python3
"""What changed in release N since the previous release, for its notes (release-notes.py): the security fixes
named in the commit messages, the upgrade notes, and the Kubernetes versions the release was tested on.

  changes.py REMOTE N > changes.json

REMOTE is the git remote with the release tags (origin); the checkout needs the history back to the previous
release (fetch-depth 0). The previous release is the published release M < N (revision.sh state) with the
highest number whose source commit is the source commit of N or one of its ancestors; none for the first
release. Between the two source commits:

  - security: every CVE-YYYY-NNNN and GHSA-xxxx-xxxx-xxxx id in a commit message, with the commits naming it;
  - upgrade notes: the commits' line in distribution/release/compat-reviewed (it wins, to correct a trailer),
    else their "Xbp-Compat:" trailers (a change someone upgrading has to act on; "none": nothing to act on);
    every commit that changes behaviour (compat.py) must have one of the two, or changes.py fails, unless the
    release's source has no compat-reviewed (a release made before the decisions existed, re-published);
  - fixed: the ids the commits fix: their "Xbp-Fixes:" trailers, and for commits made before that trailer
    existed, distribution/vex/fixed-before-trailers of the source commit ("<commit> <id>..."); ids a commit
    only names are in security, not here (release/openvex.py makes "fixed" statements of these);
  - kubernetes: the minor versions of the kind node images (kindest/node:vX.Y) the source commit's workflows
    and smoke test run on.

An OS/GeoIP refresh has the same source commit as its previous release: no commits. After a rebase onto
another upstream tag no published release is an ancestor: the previous release is then the latest published
one, "previous" names the rebase ({"from": tag, "to": tag}), the commits are those whose patch is new (compat.py
range_commits), security ids come from the upstream commits too, and the base's compat-reviewed note is an upgrade
note. The first release has no previous release ("previous": null) and lists no commits.
Exit 0 ok, 1 an error (no record of N, no git history), 2 usage.
"""
import json
import os
import re
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import compat  # noqa: E402
SECURITY_ID = re.compile(r"\b(CVE-\d{4}-\d{4,}|GHSA(?:-[23456789cfghjmpqrvwx]{4}){3})\b")
NODE = re.compile(r"kindest/node:v(\d+)\.(\d+)\.\d+")


def git(*args):
    return subprocess.run(["git", *args], check=True, capture_output=True, text=True).stdout


def revision(*args):
    return subprocess.run([os.path.join(HERE, "revision.sh"), *args], check=True, capture_output=True,
                          text=True).stdout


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
    try:
        prev = compat.previous_release(compat.published(remote, below=n), src)
    except subprocess.CalledProcessError as e:
        sys.exit(f"cannot read the earlier releases: {e.stderr.strip() if e.stderr else e}")
    previous = {"n": prev["n"], "source_commit": prev["source_commit"]} if prev else None

    commits, security, upgrade, fixed = [], {}, [], {}
    # the first release has no previous one: its notes do not list the whole history
    if previous is not None and previous["source_commit"] != src:
        try:
            hashes, rebase = compat.range_commits(previous["source_commit"], src)
            reviewed = compat.load_reviewed(src, remote)
            # a source from before the decisions existed (release 17 and older; a recovery) is not held to them
            miss = compat.missing(hashes, reviewed, rebase) if reviewed.present else []
        except compat.Error as e:
            sys.exit(str(e))
        if miss:
            compat.report(miss)
            sys.exit(f"{len(miss)} change(s) since release {previous['n']} without an upgrade decision")
        if rebase:
            previous["rebase"] = rebase
        # one record per commit: hash, subject, Xbp-Fixes trailers, body (NUL- and RS-separated)
        fmt = "--format=%H%x00%s%x00%(trailers:key=Xbp-Fixes,valueonly,separator=%x1f)%x00%B%x1e"
        out = git("log", "--no-walk=unsorted", fmt, *hashes) if hashes else ""
        for rec in out.split("\x1e"):
            rec = rec.strip("\n")
            if not rec:
                continue
            h, subject, fixes, body = rec.split("\x00", 3)
            for fid in SECURITY_ID.findall(fixes):
                fixed.setdefault(fid, []).append(h)
            commits.append({"commit": h, "subject": subject})
            for sid in sorted(set(SECURITY_ID.findall(body))):
                security.setdefault(sid, []).append({"commit": h, "subject": subject})
            upgrade += [{"commit": h, "subject": subject, "note": t} for t in compat.notes_of(compat.decisions(h, reviewed))]
        if rebase:
            # the upstream commits of the new base: the ids they name, and the base's reviewed note
            up = git("log", "--no-merges", "--format=%H%x00%s%x00%B%x1e", f"{rebase['from']}..{rebase['to']}")
            for rec in up.split("\x1e"):
                rec = rec.strip("\n")
                if rec:
                    h, subject, body = rec.split("\x00", 2)
                    for sid in sorted(set(SECURITY_ID.findall(body))):
                        security.setdefault(sid, []).append({"commit": h, "subject": subject})
            # the new base's line and every base line in between, oldest first: two base updates between releases
            # keep the first one's note. In between: reachable from the new base, not from the old one (also when the
            # new tag is on another upstream release branch, controller-v1.15.x to v1.16.0)
            passed = []
            for tag, note in reviewed.bases.items():
                if note.lower() == "none" or tag == rebase["from"]:
                    continue
                r = subprocess.run(["git", "rev-parse", "-q", "--verify", tag + "^{commit}"], capture_output=True, text=True)
                h = r.stdout.strip()
                if h and (tag == rebase["to"] or (compat.is_ancestor(h, rebase["to"]) and not compat.is_ancestor(h, rebase["from"]))):
                    passed.append((int(git("log", "-1", "--format=%ct", h)), tag, h, note))
            for _, tag, h, note in sorted(passed):
                upgrade.append({"commit": h, "subject": f"upstream {tag}", "note": note})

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
        "upgrade_notes": upgrade,
        "fixed": [{"id": k, "commits": v} for k, v in sorted(fixed.items())],
        "kubernetes": [f"{a}.{b}" for a, b in sorted(versions)],
    }, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
