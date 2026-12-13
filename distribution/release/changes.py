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

A chart-only release ships an earlier build's controller images with the chart of its own source commit: it
lists only the commits that change the chart inputs (charts/ingress-nginx, distribution/chart; chart.sh
input-hash), names only the security ids of those that change nothing else, and fixes nothing in the images. The
next release that brings new images lists the other commits since the build whose images the previous release
shipped too (their ids and "fixed" ids among them), and "images" names both builds ({"of": {"n", "source_commit"},
"since": {...}}; only when they are not the two releases' own sources).
The upgrade decisions are checked on the commits since the previous release, as the release gate checks them.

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
CHART_INPUTS = ("charts/ingress-nginx/", "distribution/chart/")   # chart.sh input-hash


def git(*args):
    return subprocess.run(["git", *args], check=True, capture_output=True, text=True).stdout


def revision(*args):
    return subprocess.run([os.path.join(HERE, "revision.sh"), *args], check=True, capture_output=True,
                          text=True).stdout


def image_build(n, record, releases):
    """(M, source commit) of the build that made the controller image of release n (record): n itself for a
    build; a refresh's is the build it refreshes (refresh_of), a chart-only release's that of the release whose
    images it ships (index_digest), back to a build through the published releases below n (releases: [(M,
    record)], highest first). None when none of them has that image."""
    for _ in range(len(releases) + 1):
        kind = record.get("kind", "build")
        if kind == "build":
            return n, record["source_commit"]
        digest = record.get("refresh_of") if kind == "refresh" else record.get("index_digest")
        n, record = next(((m, r) for m, r in releases if m < n and r.get("kind") != "chart-only"
                          and r.get("index_digest") == digest), (None, None))
        if record is None:
            return None
    return None


def chart_change(commit):
    """(the commit changes a chart input, it changes nothing else)"""
    files = [f for f in git("diff-tree", "--no-commit-id", "--name-only", "-r", "--root", commit).splitlines() if f]
    chart = [f for f in files if f.startswith(CHART_INPUTS)]
    return bool(chart), bool(chart) and len(chart) == len(files)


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
        releases = compat.published_records(remote, below=n)
        prev = compat.previous_release([(m, r["source_commit"]) for m, r in releases], src)
    except subprocess.CalledProcessError as e:
        sys.exit(f"cannot read the earlier releases: {e.stderr.strip() if e.stderr else e}")
    previous = {"n": prev["n"], "source_commit": prev["source_commit"]} if prev else None

    # the builds whose images this release and the previous one ship: other than their own sources after a
    # chart-only release (and in one)
    images = None
    if previous is not None:
        of = image_build(n, record, releases)
        since = image_build(previous["n"], dict(releases)[previous["n"]], releases)
        if of is None or since is None:
            print(f"changes.py: no published build has the images of release {n if of is None else previous['n']}: "
                  "its own source stands for them", file=sys.stderr)
            of, since = of or (n, src), since or (previous["n"], previous["source_commit"])
        if ((since[1], of[1]) != (previous["source_commit"], src)
                and not (since[1] == of[1] and previous["source_commit"] == src)):
            images = {"of": {"n": of[0], "source_commit": of[1]}, "since": {"n": since[0], "source_commit": since[1]}}

    commits, security, upgrade, fixed = [], {}, [], {}
    # the first release has no previous one: its notes do not list the whole history
    if previous is not None and (previous["source_commit"] != src or images):
        try:
            hashes, rebase = compat.range_commits(previous["source_commit"], src)
            reviewed = compat.load_reviewed(src, remote, compat.rewritten(previous["source_commit"], src))
            # a source from before the decisions existed (release 17 and older; a recovery) is not held to them
            miss = compat.missing(hashes, reviewed, rebase) if reviewed.present else []
        except compat.Error as e:
            sys.exit(str(e))
        if miss:
            compat.report(miss)
            n, bad = compat.undecided(miss), len(miss) - compat.undecided(miss)
            sys.exit("; ".join(([f"{n} change(s) since release {previous['n']} without an upgrade decision"] if n else [])
                               + ([f"{bad} base line(s) in {compat.REVIEWED} naming an unknown tag"] if bad else [])))
        if rebase:
            previous["rebase"] = rebase
        # the commits the images bring (their fixes) and those listed: the chart's since the previous release, the
        # others since the build whose images it shipped
        in_images, listed, chart_only = hashes, hashes, set()
        if images:
            try:
                in_images = compat.range_commits(images["since"]["source_commit"], images["of"]["source_commit"])[0]
            except compat.Error as e:   # after the release tag: the notes as without a chart-only release
                print(f"changes.py: the commits the images bring: {e}; listing those since release {previous['n']}",
                      file=sys.stderr)
                images = None
        if images:
            chart, img = set(hashes), set(in_images)
            kind = {h: chart_change(h) for h in chart | img}
            listed = [h for h in dict.fromkeys(in_images + hashes)
                      if (h in img and not kind[h][1]) or (h in chart and kind[h][0])]
            chart_only = {h for h in chart if kind[h][1]}
        # the ids a commit names count where its change ships: a chart-only release's images do not have the
        # fixes of the commits that change the chart and more
        keep, fixing = set(listed), set(in_images)
        naming = fixing | chart_only
        # one record per commit: hash, subject, Xbp-Fixes trailers, body (NUL- and RS-separated)
        fmt = "--format=%H%x00%s%x00%(trailers:key=Xbp-Fixes,valueonly,separator=%x1f)%x00%B%x1e"
        both = list(dict.fromkeys(listed + in_images))
        out = git("log", "--no-walk=unsorted", fmt, *both) if both else ""
        for rec in out.split("\x1e"):
            rec = rec.strip("\n")
            if not rec:
                continue
            h, subject, fixes, body = rec.split("\x00", 3)
            if h in fixing:
                for fid in SECURITY_ID.findall(fixes):
                    fixed.setdefault(fid, []).append(h)
            if h not in keep:
                continue
            commits.append({"commit": h, "subject": subject})
            if h in naming:
                for sid in sorted(set(SECURITY_ID.findall(body))):
                    security.setdefault(sid, []).append({"commit": h, "subject": subject})
            upgrade += [{"commit": h, "subject": subject, "note": t} for t in compat.notes_of(compat.decisions(h, reviewed))]
        if rebase:
            # the upstream commits of the new base: the ids they name, and the base's reviewed note
            # the upstream commits the new base brings: not those whose patch the old base has (a backport, when the
            # new base is on another upstream release branch)
            up = git("log", "--no-merges", "--cherry-pick", "--right-only", "--format=%H%x00%s%x00%B%x1e",
                     f"{rebase['from']}...{rebase['to']}")
            for rec in up.split("\x1e"):
                rec = rec.strip("\n")
                if rec:
                    h, subject, body = rec.split("\x00", 2)
                    for sid in sorted(set(SECURITY_ID.findall(body))):
                        security.setdefault(sid, []).append({"commit": h, "subject": subject})
            # the base lines recorded since the previous release (the path main took: two base updates between
            # releases keep the first one's note, whatever upstream branch either tag is on), oldest first
            then = compat.load_reviewed(previous["source_commit"]).bases
            passed = []
            for tag, note in reviewed.bases.items():
                if note.lower() == "none" or then.get(tag) == note:
                    continue
                h = compat.tag_commit(tag)   # the gates (compat.py) refuse such a line before the build
                if not h:
                    sys.exit(f"{compat.REVIEWED} names the base {tag}, a tag this repository does not have")
                passed.append((int(git("log", "-1", "--format=%ct", h)), tag, h, note))
            for _, tag, h, note in sorted(passed):
                upgrade.append({"commit": h, "subject": f"upstream {tag}", "note": note})

        try:   # fixes made before the Xbp-Fixes trailer
            before = git("show", f"{src}:distribution/vex/fixed-before-trailers")
        except subprocess.CalledProcessError:
            before = ""
        in_range = fixing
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
        **({"images": images} if images else {}),
        "commits": len(commits),
        "security": [{"id": k, "commits": v} for k, v in sorted(security.items())],
        "upgrade_notes": upgrade,
        "fixed": [{"id": k, "commits": v} for k, v in sorted(fixed.items())],
        "kubernetes": [f"{a}.{b}" for a, b in sorted(versions)],
    }, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
