#!/usr/bin/env python3
"""Whether every job that calls one of this repository's reusable workflows (uses: ./.github/workflows/X.yml)
grants each permission a job of X asks for. GitHub checks that before a run starts: one missing fails the whole
run at startup, before any job (os-refresh.yml calling release.yml without attestations: write, 2026-12-13),
and nothing else (actionlint, a pull request's run of the caller) sees it.

A job of X asks for its own permissions; without them, X's top-level ones; a job of X that calls a workflow
itself and declares none asks for what that one asks for.

  workflow-permissions.py DIR      DIR: the workflows as JSON, one <name>.yml.json per .github/workflows/<name>.yml
                                   (distribution/lint.sh converts them with yq)

Exit 0 every caller grants enough, 1 a caller grants less (listed), 2 usage.
"""
import json
import os
import sys

LEVEL = {"none": 0, "read": 1, "write": 2}
SCOPES = ("actions", "attestations", "checks", "contents", "deployments", "discussions", "id-token", "issues",
          "models", "packages", "pages", "pull-requests", "repository-projects", "security-events", "statuses")


def perms(p):
    """A permissions value as {scope: level}; None when not declared."""
    if p is None:
        return None
    if isinstance(p, str):   # read-all, write-all
        return {s: LEVEL["write" if p == "write-all" else "read"] for s in SCOPES}
    return {s: LEVEL[str(v)] for s, v in (p or {}).items()}


def merge(a, b):
    return {s: max(a.get(s, 0), b.get(s, 0)) for s in set(a) | set(b)}


def local(uses):
    return uses[len("./.github/workflows/"):] if isinstance(uses, str) and uses.startswith("./.github/workflows/") \
        else None


def main(argv):
    if len(argv) != 2 or not os.path.isdir(argv[1]):
        print(__doc__, file=sys.stderr)
        return 2
    wf = {}
    for f in sorted(os.listdir(argv[1])):
        if f.endswith(".yml.json"):
            wf[f[:-len(".json")]] = json.load(open(os.path.join(argv[1], f)))
    asks = {}

    def asked(name, seen=()):
        """{scope: level} the jobs of workflow name ask for."""
        if name in asks:
            return asks[name]
        if name in seen or name not in wf:
            raise SystemExit(f"ERROR: workflow {name}: {'a call cycle' if name in seen else 'not found'}")
        top, out = perms(wf[name].get("permissions")), {}
        for job in (wf[name].get("jobs") or {}).values():
            own = perms(job.get("permissions"))
            if own is None:
                own = asked(local(job["uses"]), seen + (name,)) if local(job.get("uses")) else (top or {})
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
                grant = perms(w.get("permissions")) or {}
            short = {s: lv for s, lv in asked(callee).items() if lv > grant.get(s, 0)}
            for s, lv in sorted(short.items()):
                have = next(k for k, v in LEVEL.items() if v == grant.get(s, 0))
                need = next(k for k, v in LEVEL.items() if v == lv)
                print(f"{name} job {jid}: calls {callee}, whose jobs ask for '{s}: {need}', but it grants "
                      f"'{s}: {have}' (the run would fail at startup)")
                bad += 1
            if not short:
                print(f"{name} job {jid} -> {callee}: ok")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
