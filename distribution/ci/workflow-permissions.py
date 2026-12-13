#!/usr/bin/env python3
"""Whether every job that calls one of this repository's reusable workflows (uses: ./.github/workflows/X.yml,
or $/.github/workflows/X.yml) grants each permission a job of X asks for. GitHub checks that before a run starts:
one missing fails the whole run at startup, before any job (os-refresh.yml calling release.yml without
attestations: write, 2026-12-13), and nothing else (actionlint, a pull request's run of the caller) sees it.

X asks for its top-level permissions when it declares them (GitHub checks them against the caller's too,
also when every job has its own), and each job of X for its own; without them, X's top-level ones (also when it
calls a workflow itself: they are its token); without either, what the workflow it calls asks for (it inherits
the caller's token). read-all and write-all cover every scope. A caller that declares no permissions at all runs with the
repository's default token: it is listed, to declare them.

  workflow-permissions.py DIR      DIR: the workflows as JSON, one <file>.json per .github/workflows/<file>
                                   (.yml or .yaml; distribution/lint.sh converts them with yq)

Exit 0 every caller grants enough, 1 a caller grants less or declares nothing (listed), 2 usage.
"""
import json
import os
import sys

LEVEL = {"none": 0, "read": 1, "write": 2}
SCOPES = ("actions", "artifact-metadata", "attestations", "checks", "contents", "deployments", "discussions",
          "id-token", "issues", "models", "packages", "pages", "pull-requests", "repository-projects",
          "security-events", "statuses")
ALL = "*"   # read-all, write-all: every scope, also one SCOPES does not name yet


def perms(p):
    """A permissions value as {scope: level}; None when not declared."""
    if p is None:
        return None
    if isinstance(p, str):   # read-all, write-all
        return {ALL: LEVEL["write" if p == "write-all" else "read"]}
    return {s: LEVEL[str(v)] for s, v in (p or {}).items()}


def level(m, s):
    return m.get(s, m.get(ALL, 0))


def merge(a, b):
    return {s: max(level(a, s), level(b, s)) for s in set(a) | set(b)}


def local(uses):
    """The file of one of this repository's workflows that uses calls: ./ (workspace-relative) or $/ (GitHub's
    self-repository form), else None."""
    for prefix in ("./.github/workflows/", "$/.github/workflows/"):
        if isinstance(uses, str) and uses.startswith(prefix):
            return uses[len(prefix):]
    return None


def main(argv):
    if len(argv) != 2 or not os.path.isdir(argv[1]):
        print(__doc__, file=sys.stderr)
        return 2
    wf = {}
    for f in sorted(os.listdir(argv[1])):
        if f.endswith((".yml.json", ".yaml.json")):
            wf[f[:-len(".json")]] = json.load(open(os.path.join(argv[1], f)))
    asks = {}

    def asked(name, seen=()):
        """{scope: level} the jobs of workflow name ask for."""
        if name in asks:
            return asks[name]
        if name in seen or name not in wf:
            raise SystemExit(f"ERROR: workflow {name}: {'a call cycle' if name in seen else 'not found'}")
        top = perms(wf[name].get("permissions"))
        out = dict(top or {})
        for job in (wf[name].get("jobs") or {}).values():
            own = perms(job.get("permissions"))
            if own is None:
                own = top if top is not None else \
                    asked(local(job["uses"]), seen + (name,)) if local(job.get("uses")) else {}
            out = merge(out, own)
        asks[name] = out
        return out

    bad = 0
    for name, w in wf.items():
        for jid, job in (w.get("jobs") or {}).items():
            callee = local(job.get("uses"))
            if not callee:
                continue
            grant = perms(job.get("permissions"))
            if grant is None:
                grant = perms(w.get("permissions"))
            if grant is None:
                print(f"{name} job {jid}: calls {callee} with the repository's default token (no permissions in "
                      f"the job or the workflow): declare them")
                bad += 1
                continue
            want = asked(callee)
            scopes = (set(want) | (set(SCOPES) if ALL in want else set())) - {ALL}
            short = {s: level(want, s) for s in scopes if level(want, s) > level(grant, s)}
            if level(want, ALL) > level(grant, ALL):   # read-all or write-all covers scopes no map can name
                short["every scope (" + ("write" if want[ALL] == 2 else "read") + "-all)"] = want[ALL]
            for s, lv in sorted(short.items()):
                have = next(k for k, v in LEVEL.items() if v == level(grant, s))
                need = next(k for k, v in LEVEL.items() if v == lv)
                print(f"{name} job {jid}: calls {callee}, whose jobs ask for '{s}: {need}', but it grants "
                      f"'{s}: {have}' (the run would fail at startup)")
                bad += 1
            if not short:
                print(f"{name} job {jid} -> {callee}: ok")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
