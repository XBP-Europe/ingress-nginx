#!/usr/bin/env python3
"""Upgrade-note decisions: every commit that changes what the controller, its nginx configuration or the chart
does needs one, so that the release notes' "Upgrade notes" (changes.py, release-notes.py) can be trusted, and a
release says "no change needs action" only when someone decided so for each change.

A decision is an "Xbp-Compat:" trailer on the commit: the note someone upgrading has to act on, or "none".
distribution/release/compat-reviewed holds the decisions made after a commit was merged without one, and the
decisions on rebases onto a new upstream base:

  <commit> none|<note>        the full hash, or at least 12 characters of it
  base <tag> none|<note>      the upstream changes up to <tag> (controller-vX.Y.Z), after a rebase onto it

The behaviour paths (BEHAVIOUR): the controller's code (internal/, cmd/, pkg/), the image's nginx files
(rootfs/etc/nginx/: template, Lua) and the chart's templates and values; tests and test data are not.

  compat.py check BASE HEAD         the commits BASE..HEAD (a pull request) that need a decision and have none;
                                    compat-reviewed is read from HEAD
  compat.py release REMOTE COMMIT   the same for a release of COMMIT, since the latest published release whose
                                    source commit is COMMIT or an ancestor; after a rebase (none is), since the
                                    latest published release by patch: the commits on top of COMMIT's upstream
                                    base whose patch is not on top of that release's, plus the base itself

Exit 0 nothing missing, 1 some decisions missing (listed) or an error, 2 usage.
"""
import json
import os
import re
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
REVIEWED = "distribution/release/compat-reviewed"
BEHAVIOUR = re.compile(r"^(internal|cmd|pkg)/|^rootfs/etc/nginx/|^charts/ingress-nginx/(templates/|values\.yaml$)")
NOT_BEHAVIOUR = re.compile(r"_test\.go$|(^|/)testdata/|(^|/)tests?/")
UPSTREAM_TAG = "controller-v[0-9]*"  # upstream's controller tags; ours carry "-xbp.N"


class Error(Exception):
    pass


def git(*args):
    r = subprocess.run(["git", *args], capture_output=True, text=True)
    if r.returncode != 0:
        raise Error(f"git {' '.join(args)}: {r.stderr.strip()}")
    return r.stdout


def is_ancestor(a, b):
    return subprocess.run(["git", "merge-base", "--is-ancestor", a, b], capture_output=True).returncode == 0


def behaviour_files(commit):
    files = git("diff-tree", "--no-commit-id", "--name-only", "-r", "--root", commit).split()
    return [f for f in files if BEHAVIOUR.search(f) and not NOT_BEHAVIOUR.search(f)]


def trailers(commit):
    out = git("log", "-1", "--format=%(trailers:key=Xbp-Compat,valueonly,separator=%x1f)", commit)
    return [t.strip() for t in out.strip("\n").split("\x1f") if t.strip()]


def load_reviewed(rev):
    """(commits, bases) of compat-reviewed at rev: {hash prefix: note or "none"}, {tag: note or "none"}."""
    try:
        text = git("show", f"{rev}:{REVIEWED}")
    except Error:
        return {}, {}
    commits, bases = {}, {}
    for n, line in enumerate(text.splitlines(), 1):
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        parts = line.split(None, 2)
        if parts[0] == "base" and len(parts) == 3:
            bases[parts[1]] = parts[2].strip()
        elif re.fullmatch(r"[0-9a-f]{12,40}", parts[0]) and len(parts) >= 2:
            commits[parts[0]] = line.split(None, 1)[1].strip()
        else:
            raise Error(f"{REVIEWED}:{n}: not '<commit> none|<note>' or 'base <tag> none|<note>': {line}")
    return commits, bases


def reviewed_note(commit, commits):
    for prefix, note in commits.items():
        if commit.startswith(prefix):
            return note
    return None


def decisions(commit, commits):
    """The commit's decisions (trailers, else its compat-reviewed entry); [] when it has none."""
    t = trailers(commit)
    if t:
        return t
    note = reviewed_note(commit, commits)
    return [note] if note else []


def notes_of(decs):
    return [d for d in decs if d.lower() != "none"]


def upstream_base(commit):
    """The upstream tag commit is built on (the nearest controller-vX.Y.Z without a "-" suffix), or None."""
    r = subprocess.run(["git", "describe", "--tags", "--abbrev=0", "--match", UPSTREAM_TAG, "--exclude",
                        "controller-v*-*", commit], capture_output=True, text=True)
    return r.stdout.strip() or None


def patch_ids(rng):
    """{patch id: commit} of the non-merge commits of rng; commits without a diff have none."""
    log = subprocess.run(["git", "log", "--no-merges", "-p", "--format=commit %H", rng], capture_output=True,
                         check=True).stdout
    out = subprocess.run(["git", "patch-id", "--stable"], input=log, capture_output=True, check=True).stdout
    return {line.split()[0]: line.split()[1] for line in out.decode().splitlines() if line.strip()}


def range_commits(prev_src, src):
    """The commits a release of src brings since a release of prev_src: (commits, rebase or None).

    Same base: prev_src..src. After a rebase onto another upstream tag: the commits on top of src's base whose
    patch is not on top of prev_src's base, and rebase = {"from": tag, "to": tag}."""
    if prev_src == src or is_ancestor(prev_src, src):
        return git("rev-list", "--no-merges", "--reverse", f"{prev_src}..{src}").split(), None
    old, new = upstream_base(prev_src), upstream_base(src)
    if not old or not new:
        raise Error(f"release source {src[:12]} does not descend from {prev_src[:12]}, and the upstream base of "
                    f"{'both' if not old and not new else src[:12] if not new else prev_src[:12]} is unknown "
                    f"(no {UPSTREAM_TAG} tag)")
    before = set(patch_ids(f"{old}..{prev_src}"))
    mine = git("rev-list", "--no-merges", "--reverse", f"{new}..{src}").split()
    now = patch_ids(f"{new}..{src}")
    kept = {c for pid, c in now.items() if pid in before}
    return [c for c in mine if c not in kept], {"from": old, "to": new}


def missing(commits, rev, rebase=None):
    """The commits (with their behaviour files) and the base that need a decision and have none."""
    reviewed, bases = load_reviewed(rev)
    out = []
    for c in commits:
        files = behaviour_files(c)
        if files and not decisions(c, reviewed):
            out.append({"commit": c, "subject": git("log", "-1", "--format=%s", c).strip(), "files": files})
    if rebase and rebase["from"] != rebase["to"] and rebase["to"] not in bases:
        out.append({"base": rebase["to"], "from": rebase["from"]})
    return out


def published(remote, below=None):
    """[(N, source commit)] of the published releases (below N), highest first."""
    rev = os.path.join(HERE, "revision.sh")
    tags = git("ls-remote", "--refs", "--tags", remote, "refs/tags/xbp-rev/*")
    out = []
    for m in sorted((int(x) for x in re.findall(r"refs/tags/xbp-rev/(\d+)$", tags, re.M)), reverse=True):
        if below is not None and m >= below:
            continue
        state = subprocess.run([rev, "state", remote, str(m)], capture_output=True, text=True, check=True).stdout
        if state.strip() == "published":
            rec = subprocess.run([rev, "record", remote, str(m)], capture_output=True, text=True, check=True).stdout
            out.append((m, json.loads(rec)["source_commit"]))
    return out


def previous_release(releases, src):
    """The release src is compared with: the highest whose source is src or an ancestor; else (a rebase) the
    highest of all; None for the first release. {"n", "source_commit", "rebased"}."""
    for m, s in releases:
        if s == src or is_ancestor(s, src):
            return {"n": m, "source_commit": s, "rebased": False}
    if releases:
        m, s = releases[0]
        return {"n": m, "source_commit": s, "rebased": True}
    return None


def report(miss):
    for x in miss:
        if "base" in x:
            print(f"MISSING the upstream base {x['base']} (rebased from {x['from']}): review its upstream changes and "
                  f"record 'base {x['base']} none|<note>' in {REVIEWED}")
        else:
            print(f"MISSING {x['commit'][:12]} {x['subject']}: changes {', '.join(x['files'][:4])}"
                  f"{' …' if len(x['files']) > 4 else ''}")
    if miss:
        print(f"Give each an upgrade decision: an 'Xbp-Compat: <what someone upgrading must do>' or "
              f"'Xbp-Compat: none' trailer (git commit --amend before merging), or after the merge a line in "
              f"{REVIEWED} (CONTRIBUTING.md, \"Upgrade notes\").")


def main(argv):
    try:
        if len(argv) == 4 and argv[1] == "check":
            base, head = argv[2], argv[3]
            commits = git("rev-list", "--no-merges", "--reverse", f"{base}..{head}").split()
            miss = missing(commits, head)
            print(f"{len(commits)} commits, {sum(1 for c in commits if behaviour_files(c))} change behaviour, "
                  f"{len(miss)} without an upgrade decision")
        elif len(argv) == 4 and argv[1] == "release":
            remote, src = argv[2], git("rev-parse", argv[3] + "^{commit}").strip()
            prev = previous_release(published(remote), src)
            if prev is None:
                print("no published release: nothing to compare with")
                return 0
            commits, rebase = range_commits(prev["source_commit"], src)
            miss = missing(commits, src, rebase)
            how = f", rebased from {rebase['from']} onto {rebase['to']}" if rebase else ""
            print(f"since release {prev['n']} ({prev['source_commit'][:12]}{how}): {len(commits)} commits, "
                  f"{len(miss)} without an upgrade decision")
        else:
            print(__doc__, file=sys.stderr)
            return 2
    except (Error, subprocess.CalledProcessError) as e:
        print(f"ERROR: {e}", file=sys.stderr)
        return 1
    report(miss)
    return 1 if miss else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
