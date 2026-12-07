#!/usr/bin/env python3
"""The SLSA v1 provenance of one platform image of a release build (plan §7 step 1), from the build record
that build-ingress-nginx.sh --push writes (build.json) and the GitHub Actions run that built it.

  provenance.py controller|base|certgen|refresh BUILD_JSON WORKFLOW_PATH > predicate.json

WORKFLOW_PATH is the workflow that builds and signs (.github/workflows/release.yml): the builder id is that
workflow at the run's ref, which is also the signing identity, even when another workflow calls it. The build
type is GitHub's (https://actions.github.io/buildtypes/workflow/v1); resolvedDependencies name the source
commit and every input by digest: for the controller its base, the Go build image and the GeoIP database,
for the base the source only (every archive it compiles is pinned by sha256 in that commit), for certgen
(build-certgen.sh's build.json) the Go build image and its distroless base, for a refresh
(distribution/refresh/build-refresh.sh's build.json) the baseline build, the .apk set (name "apk-set": the
refresh guard takes it from here, plan §9.5 step 1) and the GeoIP database.

Reads GITHUB_SERVER_URL, GITHUB_REPOSITORY, GITHUB_REF, GITHUB_SHA, GITHUB_EVENT_NAME, GITHUB_REPOSITORY_ID,
GITHUB_REPOSITORY_OWNER_ID, RUNNER_ENVIRONMENT, GITHUB_RUN_ID, GITHUB_RUN_ATTEMPT. Refuses a build of
another commit than the run's, and a record without a digest. Exit 0 ok, 1 refused, 2 usage.
"""
import json
import os
import re
import sys
from urllib.parse import quote

DIGEST = re.compile(r"^sha256:[0-9a-f]{64}$")


def die(msg):
    print(f"ERROR: {msg}", file=sys.stderr)
    sys.exit(1)


def env(name):
    v = os.environ.get(name, "")
    if not v:
        die(f"{name} is not set (provenance.py runs in GitHub Actions, or the tests set it)")
    return v


def oci(repository, digest, tag=None):
    """An image as a resource descriptor: a purl of type oci (https://github.com/package-url/purl-spec)."""
    if not DIGEST.match(digest or ""):
        die(f"{repository}: no digest ({digest!r})")
    name = repository.rsplit("/", 1)[-1]
    qualifiers = "repository_url=" + quote(repository, safe="/.:")
    if tag:
        qualifiers += "&tag=" + quote(tag, safe=".-_")
    return {"uri": f"pkg:oci/{name}@{quote(digest, safe='')}?{qualifiers}",
            "digest": {"sha256": digest.split(":", 1)[1]}}


def main(argv):
    if len(argv) != 4 or argv[1] not in ("controller", "base", "certgen", "refresh"):
        print(__doc__, file=sys.stderr)
        return 2
    image, build_json, workflow_path = argv[1:]
    rec = json.load(open(build_json, encoding="utf-8"))
    server, repo, ref, sha = env("GITHUB_SERVER_URL"), env("GITHUB_REPOSITORY"), env("GITHUB_REF"), env("GITHUB_SHA")
    if not workflow_path.startswith(".github/workflows/"):
        die(f"the workflow path must be .github/workflows/<file>, not {workflow_path!r}")
    repo_url = f"{server}/{repo}"

    if image in ("certgen", "refresh") and rec.get("kind") != image or \
            image in ("controller", "base") and rec.get("kind") in ("certgen", "refresh"):
        die(f"{build_json} is no build record of the {image}")

    def golang():
        go = rec.get("go_image", "")
        m = re.match(r"^golang:([^@]+)@(sha256:[0-9a-f]{64})$", go)
        if not m:
            die(f"{build_json}: go_image is {go!r}, not golang:<tag>@sha256:<64 hex>")
        return oci("docker.io/library/golang", m.group(2), m.group(1))

    if image != "refresh" and rec.get("commit") != sha:
        die(f"{build_json} is a build of {rec.get('commit')}, this run is at {sha}")
    deps = [{"uri": f"git+{repo_url}@{ref}", "digest": {"gitCommit": sha}}]
    if image == "refresh":
        brepo, bdig = rec["baseline"].split("@")
        deps.append(dict(oci(brepo, bdig), name="baseline"))
        deps.append(dict(oci(rec["refresh"]["repository"], rec["apk_set"]["digest"]), name="apk-set"))
        geoip = rec["geoip"]
        deps.append({"name": "GeoLite2-Country.mmdb (DB-IP IP to Country Lite " + geoip["release"] + ")",
                     "uri": geoip["url"], "digest": {"sha256": geoip["sha256"]}})
    if image == "certgen":
        deps.append(golang())
        m = re.match(r"^([^@:]+(?:/[^@:]+)*)(?::([^@]+))?@(sha256:[0-9a-f]{64})$", rec.get("base_image", ""))
        if not m:
            die(f"{build_json}: base_image is {rec.get('base_image')!r}, not <repository>[:<tag>]@sha256:<64 hex>")
        deps.append(oci(m.group(1), m.group(3), m.group(2)))
    if image == "controller":
        base = rec["base"]
        deps.append(oci(base["repository"], base["digest"], base.get("tag")))
        deps.append(golang())
        geoip = rec.get("geoip")
        if geoip:
            if not re.match(r"^[0-9a-f]{64}$", geoip.get("sha256", "")) or not geoip.get("url", "").startswith("https://"):
                die(f"{build_json}: the GeoIP database has no sha256 or https URL: {geoip}")
            deps.append({"name": "GeoLite2-Country.mmdb (DB-IP IP to Country Lite " + geoip.get("release", "?") + ")",
                         "uri": geoip["url"], "digest": {"sha256": geoip["sha256"]},
                         "annotations": {"digest": "of the unpacked database, as the image carries it"}})
    subject = rec[image] if image != "refresh" else rec["refresh"]
    if not DIGEST.match(subject.get("digest", "")):
        die(f"{build_json}: no digest for the {image}")

    predicate = {
        "buildDefinition": {
            "buildType": "https://actions.github.io/buildtypes/workflow/v1",
            "externalParameters": {"workflow": {"ref": ref, "repository": repo_url, "path": workflow_path}},
            "internalParameters": {"github": {
                "event_name": env("GITHUB_EVENT_NAME"),
                "repository_id": env("GITHUB_REPOSITORY_ID"),
                "repository_owner_id": env("GITHUB_REPOSITORY_OWNER_ID"),
                "runner_environment": env("RUNNER_ENVIRONMENT"),
            }},
            "resolvedDependencies": deps,
        },
        "runDetails": {
            "builder": {"id": f"{repo_url}/{workflow_path}@{ref}"},
            "metadata": {"invocationId":
                         f"{repo_url}/actions/runs/{env('GITHUB_RUN_ID')}/attempts/{env('GITHUB_RUN_ATTEMPT')}"},
        },
    }
    json.dump(predicate, sys.stdout, indent=2, sort_keys=True)
    print()
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
