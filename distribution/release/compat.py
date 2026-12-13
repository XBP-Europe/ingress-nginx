#!/usr/bin/env python3
"""Upgrade-note decisions: every commit that changes what the controller, its nginx configuration or the chart
does needs one, so that the release notes' "Upgrade notes" (changes.py, release-notes.py) can be trusted, and a
release says "no change needs action" only when someone decided so for each change.

A decision is an "Xbp-Compat:" trailer on the commit: the note someone upgrading has to act on, or "none".
distribution/release/compat-reviewed holds the decisions made after a commit was merged (also to correct a
trailer: its line wins), and the decisions on rebases onto a new upstream base (CONTRIBUTING.md, "Upgrade
notes"):

  <commit> none|<note>        the full hash, or at least 12 characters of it
  base <tag> none|<note>      the upstream changes up to <tag> (controller-vX.Y.Z), after a rebase onto it

A base update puts the new hashes into the lines whose commits it rewrote (compat.py rebase --write). A line
that still names an old hash keeps covering its commit: a commit with the same author, author date and subject,
or the same patch, is the same change (the listed commit is fetched by its full hash when the clone does not have
it; once the server has collected it, the release names the commit and its line needs the new hash). Rewritten
hashes only come in a release across the rewrite (its previous release's source is not an ancestor), so only
there, and only to a listed commit that is no longer in the history, is a commit matched so; otherwise (a pull
request, any other release) a commit repeating a listed commit's patch (a reapply after a revert, a second
cherry-pick) is another change and needs its own decision.

The behaviour paths (BEHAVIOUR): the controller's code (internal/, cmd/, pkg/), the image's nginx files
(rootfs/etc/nginx/: template, Lua), the chart's templates and values and our overlay of them
(distribution/chart/); tests and test data are not.

  compat.py check BASE HEAD         the commits BASE..HEAD (a pull request) that need a decision and have none;
                                    compat-reviewed is read from HEAD, and each of its base lines must name an
                                    upstream tag the clone has
  compat.py release REMOTE COMMIT   the same for a release of COMMIT, since the latest published release whose
                                    source commit is COMMIT or an ancestor; after a base update (none is), since
                                    the latest published release: the commits on top of COMMIT's upstream base
                                    that are not on top of that release's base (same author, date and subject,
                                    or the same patch), plus the base itself when it changed
  compat.py rebase REMOTE OLD NEW [--write]
                                    a base update from OLD (main before it) to NEW (the rebased series): our
                                    commits on top of OLD's upstream base whose counterpart on top of NEW's (the
                                    same author, date and subject, or the same patch) changes other lines, and
                                    those without one (dropped, or folded into another commit), each with the
                                    first published release that has it: the release after the base update does
                                    not list them, so the base line's note says what they mean for someone
                                    upgrading; and the compat-reviewed lines (of NEW) naming a commit the rebase
                                    rewrote: --write puts their counterparts' hashes into compat-reviewed (HEAD
                                    must be NEW), to commit on top of it

Exit 0 nothing missing, 1 some decisions missing (listed on stderr) or an error, 2 usage. rebase: exit 1 while a
compat-reviewed line names a commit the rebase rewrote, or on an error; what it lists besides is for review.
"""
import json
import os
import re
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
REVIEWED = "distribution/release/compat-reviewed"
BEHAVIOUR = re.compile(r"^(internal|cmd|pkg)/|^rootfs/etc/nginx/|^charts/ingress-nginx/(templates/|values\.yaml$)|"
                       r"^distribution/chart/(templates/|values\.yaml$)")
NOT_BEHAVIOUR = re.compile(r"_test\.go$|(^|/)testdata/|(^|/)tests?/")
UPSTREAM_TAG = "controller-v[0-9]*"  # upstream's controller tags; ours carry "-xbp.N"
BASE_TAG = re.compile(r"controller-v\d+\.\d+\.\d+")   # what a base line names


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


def identity(commit):
    """What a rebase or cherry-pick keeps: the author, the author date and the subject."""
    return git("log", "-1", "--format=%ae%x00%at%x00%s", commit).strip("\n")


def patch_id(commit):
    """The stable patch id of one commit, or None (no diff)."""
    log = subprocess.run(["git", "show", "--format=commit %H", "-p", commit], capture_output=True, check=True).stdout
    out = subprocess.run(["git", "patch-id", "--stable"], input=log, capture_output=True, check=True).stdout.decode()
    return out.split()[0] if out.strip() else None


def change_id(commit):
    """The patch id of only the lines a commit changes: a rebase that changes the lines around them (a conflict
    fixed by taking upstream's line) keeps it, patch_id it does not."""
    log = subprocess.run(["git", "show", "-U0", "--format=commit %H", "-p", commit], capture_output=True,
                         check=True).stdout
    out = subprocess.run(["git", "patch-id", "--stable"], input=log, capture_output=True, check=True).stdout.decode()
    return out.split()[0] if out.strip() else None


def has_commit(h):
    return subprocess.run(["git", "cat-file", "-e", f"{h}^{{commit}}"], capture_output=True).returncode == 0


def tag_commit(tag):
    """The commit of an upstream tag (controller-vX.Y.Z) this clone has, or None."""
    if not BASE_TAG.fullmatch(tag):
        return None
    r = subprocess.run(["git", "rev-parse", "-q", "--verify", f"refs/tags/{tag}^{{commit}}"],
                       capture_output=True, text=True)
    return r.stdout.strip() or None


class Reviewed:
    """compat-reviewed at a revision: commit lines (matched by hash prefix, or across a rewrite by identity or
    patch) and base lines."""

    def __init__(self, rev, remote=None, rewritten=False):
        self.commits, self.bases, self._keys = {}, {}, None
        self.rev, self.remote, self.rewritten = rev, remote, rewritten
        try:
            text = git("show", f"{rev}:{REVIEWED}")
        except Error:
            self.present = False
            return
        self.present = True
        for n, line in enumerate(text.splitlines(), 1):
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            parts = line.split(None, 2)
            if parts[0] == "base" and len(parts) == 3:
                self.bases[parts[1]] = parts[2].strip()
            elif re.fullmatch(r"[0-9a-f]{12,40}", parts[0]) and len(parts) >= 2:
                self.commits[parts[0]] = line.split(None, 1)[1].strip()
            else:
                raise Error(f"{REVIEWED}:{n}: not '<commit> none|<note>' or 'base <tag> none|<note>': {line}")

    def _resolve(self):
        """{identity: note} and {patch id: note} of the listed commits this clone has or can fetch and that are not
        in rev's history (rewritten by a base update)."""
        if self._keys is None:
            by_id, by_patch = {}, {}
            for h, note in self.commits.items():
                if not has_commit(h) and self.remote and len(h) == 40:
                    subprocess.run(["git", "fetch", "-q", "--no-tags", self.remote, h], capture_output=True)
                if has_commit(h) and not is_ancestor(h, self.rev):
                    by_id[identity(h)] = note
                    p = patch_id(h)
                    if p:
                        by_patch[p] = note
            self._keys = (by_id, by_patch)
        return self._keys

    def unknown_bases(self):
        """The base lines' tags that are not an upstream tag this clone has (a typo, or a tag never pushed):
        the release notes could not place their note."""
        return [t for t in self.bases if not tag_commit(t)]

    def note(self, commit):
        for prefix, note in self.commits.items():
            if commit.startswith(prefix):
                return note
        if not self.commits or not self.rewritten:
            return None
        by_id, by_patch = self._resolve()
        if identity(commit) in by_id:
            return by_id[identity(commit)]
        p = patch_id(commit)
        return by_patch.get(p) if p else None


def load_reviewed(rev, remote=None, rewritten=False):
    """rewritten: the commits are those of a release across a rewrite (rewritten(), range_commits)."""
    return Reviewed(rev, remote, rewritten)


def rewritten(prev_src, src):
    """Whether a release of src since a release of prev_src crosses a rewrite of the history (a base update)."""
    return not (prev_src == src or is_ancestor(prev_src, src))


def decisions(commit, reviewed):
    """The commit's decisions: its compat-reviewed line (which wins, to correct a trailer), else its trailers;
    [] when it has none."""
    note = reviewed.note(commit)
    return [note] if note else trailers(commit)


def notes_of(decs):
    return [d for d in decs if d.lower() != "none"]


def upstream_base(commit):
    """The upstream tag commit is built on (the nearest controller-vX.Y.Z without a suffix), or None."""
    r = subprocess.run(["git", "describe", "--tags", "--abbrev=0", "--match", UPSTREAM_TAG, "--exclude",
                        "controller-v*-*", commit], capture_output=True, text=True)
    return r.stdout.strip() or None


def range_commits(prev_src, src):
    """The commits a release of src brings since a release of prev_src: (commits, rebase or None).

    prev_src an ancestor: prev_src..src. Otherwise (a base update rewrote the history): the commits on top of src's
    upstream base that are not on top of prev_src's, by identity (author, author date, subject: a rebase keeps it,
    a conflict fix does not change it) or by patch; rebase = {"from": tag, "to": tag} when the base changed."""
    if not rewritten(prev_src, src):
        return git("rev-list", "--no-merges", "--reverse", f"{prev_src}..{src}").split(), None
    old, new = upstream_base(prev_src), upstream_base(src)
    if not old or not new:
        raise Error(f"release source {src[:12]} does not descend from {prev_src[:12]}, and the upstream base of "
                    f"{'both' if not old and not new else src[:12] if not new else prev_src[:12]} is unknown "
                    f"(no {UPSTREAM_TAG} tag)")
    before = git("rev-list", "--no-merges", f"{old}..{prev_src}").split()
    ids, patches = {identity(c) for c in before}, {patch_id(c) for c in before} - {None}
    mine = git("rev-list", "--no-merges", "--reverse", f"{new}..{src}").split()
    fresh = [c for c in mine if identity(c) not in ids and patch_id(c) not in patches]
    return fresh, ({"from": old, "to": new} if old != new else None)


def counterparts(before, after):
    """{commit of before: the commit of after with its identity, else with its patch, or None}. Each commit of
    after is the counterpart of one commit at most, in order: of a commit and its reapply (a cherry-pick keeps the
    identity and the patch), a rebase that keeps only one leaves the other without."""
    out, taken = dict.fromkeys(before), set()
    for key in (identity, patch_id):
        free = {}
        for c in after:
            k = None if c in taken else key(c)
            if k:
                free.setdefault(k, []).append(c)
        for c in before:
            k = None if out[c] else key(c)
            if k and free.get(k):
                out[c] = free[k].pop(0)
                taken.add(out[c])
    return out


def subject(commit):
    return git("log", "-1", "--format=%s", commit).strip()


def base_update(remote, old, new, write):
    """compat.py rebase (the module docstring); returns the exit status."""
    old_base, new_base = upstream_base(old), upstream_base(new)
    if not old_base or not new_base:
        raise Error(f"no upstream base ({UPSTREAM_TAG} tag) below {(new if old_base else old)[:12]}")
    before = git("rev-list", "--no-merges", "--reverse", f"{old_base}..{old}").split()
    after = git("rev-list", "--no-merges", "--reverse", f"{new_base}..{new}").split()
    pairs = counterparts(before, after)
    releases = sorted(published(remote))   # lowest first
    series = {}

    def has(s, c):
        """Whether the release of source s has c: by hash, or for a release from before an earlier rewrite of
        OLD's history (s is not an ancestor of OLD), by identity or patch, as a release across it compares."""
        if not has_commit(s):
            subprocess.run(["git", "fetch", "-q", "--no-tags", remote, s], capture_output=True)
            if not has_commit(s):
                raise Error(f"cannot fetch release source {s[:12]}")
        if is_ancestor(c, s):
            return True
        if is_ancestor(s, old):
            return False
        if s not in series:
            b = upstream_base(s)
            cs = git("rev-list", "--no-merges", f"{b}..{s}").split() if b else []
            series[s] = ({identity(x) for x in cs}, {patch_id(x) for x in cs} - {None})
        ids, patches = series[s]
        return identity(c) in ids or patch_id(c) in patches

    def released(c):
        n = next((m for m, s in releases if has(s, c)), None)
        return f"in release {n}" if n else "not released"

    changed = [(c, m) for c, m in pairs.items() if m and change_id(c) != change_id(m)]
    dropped = [c for c, m in pairs.items() if not m]
    print(f"{old_base}..{old[:12]} onto {new_base}..{new[:12]}: {len(before)} commits, {len(changed)} of them "
          f"changed, {len(dropped)} without a counterpart")
    for c, m in changed:
        print(f"CHANGED  {c[:12]} -> {m[:12]} {subject(c)} ({released(c)}): changes other lines now")
    for c in dropped:
        print(f"DROPPED  {c[:12]} {subject(c)} ({released(c)}): dropped, or folded into another commit")
    if changed or dropped:
        print("The release after the base update lists none of these: the base line's note says what they mean for "
              "someone upgrading (a released change gone or changed, an unreleased one folded into another)")

    try:
        text = git("show", f"{new}:{REVIEWED}")
    except Error:
        return 0
    out, stale = [], 0
    for line in text.splitlines(keepends=True):
        parts = line.split()
        h = parts[0] if len(parts) >= 2 and re.fullmatch(r"[0-9a-f]{12,40}", parts[0]) else None
        if h and not has_commit(h) and len(h) == 40:
            subprocess.run(["git", "fetch", "-q", "--no-tags", remote, h], capture_output=True)
        if not h or (has_commit(h) and is_ancestor(h, new)):
            out.append(line)
            continue
        if not has_commit(h):
            print(f"UNKNOWN  {REVIEWED}: {h} is no commit this clone has or can fetch: its line covers nothing")
            out.append(line)
            continue
        full = git("rev-parse", f"{h}^{{commit}}").strip()
        m = pairs[full] if full in pairs else counterparts([full], after)[full]
        if m is None:
            print(f"NO MATCH {REVIEWED}: {h[:12]} {subject(full)}: no counterpart, its line covers nothing")
            out.append(line)
            continue
        stale += 1
        note = ": it changes other lines now, check the decision" if change_id(full) != change_id(m) else ""
        print(f"REWRITE  {REVIEWED}: {h[:12]} -> {m[:12]} {subject(full)}{note}")
        out.append(line.replace(h, m, 1))
    if not stale:
        return 0
    if not write:
        print(f"{stale} line(s) of {REVIEWED} name a commit the rebase rewrote: on NEW, run compat.py rebase {remote} "
              f"{old[:12]} HEAD --write and commit the result")
        return 1
    if git("rev-parse", "HEAD").strip() != new:
        raise Error(f"--write needs HEAD at {new[:12]}")
    path = os.path.join(git("rev-parse", "--show-toplevel").strip(), REVIEWED)
    if subprocess.run(["git", "diff", "--quiet", "HEAD", "--", path]).returncode != 0:
        raise Error(f"{REVIEWED} has local changes")
    with open(path, "w") as f:
        f.write("".join(out))
    print(f"wrote {stale} new hash(es) into {REVIEWED}: commit it (signed off) on top of {new[:12]}")
    return 0


def missing(commits, reviewed, rebase=None):
    """The commits (with their behaviour files) and the base that need a decision and have none, and the base
    lines naming a tag this clone does not have (both gates fail on them before anything is built or tagged;
    changes.py, after the release tag, could not make the notes)."""
    out = []
    for c in commits:
        files = behaviour_files(c)
        if files and not decisions(c, reviewed):
            out.append({"commit": c, "subject": git("log", "-1", "--format=%s", c).strip(), "files": files})
    if rebase and rebase["to"] not in reviewed.bases:
        out.append({"base": rebase["to"], "from": rebase["from"]})
    out += [{"base": t, "unknown": True} for t in reviewed.unknown_bases()]
    return out


def undecided(miss):
    return sum(1 for x in miss if "unknown" not in x)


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
    """The release src is compared with: the highest whose source is src or an ancestor; else (a base update)
    the highest of all; None for the first release. {"n", "source_commit", "rebased"}."""
    for m, s in releases:
        if s == src or is_ancestor(s, src):
            return {"n": m, "source_commit": s, "rebased": False}
    if releases:
        m, s = releases[0]
        return {"n": m, "source_commit": s, "rebased": True}
    return None


def unknown(miss):
    n = len(miss) - undecided(miss)
    return f", {n} base line(s) naming an unknown tag" if n else ""


def report(miss, file=sys.stderr):
    for x in miss:
        if "unknown" in x:
            print(f"UNKNOWN base {x['base']} in {REVIEWED}: not an upstream tag (controller-vX.Y.Z) this repository "
                  f"has; correct the line, or push the tag (git push origin refs/tags/{x['base']})", file=file)
        elif "base" in x:
            print(f"MISSING the upstream base {x['base']} (rebased from {x['from']}): review its upstream changes and "
                  f"record 'base {x['base']} none|<note>' in {REVIEWED}", file=file)
        else:
            print(f"MISSING {x['commit'][:12]} {x['subject']}: changes {', '.join(x['files'][:4])}"
                  f"{' …' if len(x['files']) > 4 else ''}", file=file)
    if undecided(miss):
        print(f"Give each an upgrade decision: an 'Xbp-Compat: <what someone upgrading must do>' or "
              f"'Xbp-Compat: none' trailer (git commit --amend before merging), or after the merge a line in "
              f"{REVIEWED} (CONTRIBUTING.md, \"Upgrade notes\").", file=file)


def main(argv):
    try:
        if len(argv) == 4 and argv[1] == "check":
            base, head = argv[2], argv[3]
            commits = git("rev-list", "--no-merges", "--reverse", f"{base}..{head}").split()
            miss = missing(commits, load_reviewed(head))
            print(f"{len(commits)} commits, {sum(1 for c in commits if behaviour_files(c))} change behaviour, "
                  f"{undecided(miss)} without an upgrade decision{unknown(miss)}")
        elif len(argv) == 4 and argv[1] == "release":
            remote, src = argv[2], git("rev-parse", argv[3] + "^{commit}").strip()
            prev = previous_release(published(remote), src)
            if prev is None:
                print("no published release: nothing to compare with")
                return 0
            commits, rebase = range_commits(prev["source_commit"], src)
            miss = missing(commits, load_reviewed(src, remote, rewritten(prev["source_commit"], src)), rebase)
            how = f", rebased from {rebase['from']} onto {rebase['to']}" if rebase else ""
            print(f"since release {prev['n']} ({prev['source_commit'][:12]}{how}): {len(commits)} commits, "
                  f"{undecided(miss)} without an upgrade decision{unknown(miss)}")
            if prev["rebased"]:
                print(f"our commits the rewrite dropped or changed since release {prev['n']}: compat.py rebase "
                      f"{remote} {prev['source_commit'][:12]} {src[:12]}")
        elif len(argv) in (5, 6) and argv[1] == "rebase" and argv[5:] in ([], ["--write"]):
            old, new = (git("rev-parse", a + "^{commit}").strip() for a in argv[3:5])
            return base_update(argv[2], old, new, argv[5:] == ["--write"])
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
