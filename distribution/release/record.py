#!/usr/bin/env python3
"""The release record of a build (plan §7 step 3): what xbp-rev/<N> carries, from the run's staged record
(stage.sh record, with its certgen part) and its gate (gate.sh predicate and the attestation's digest).

  record.py build STAGED_JSON GATE_JSON GATE_ATTESTATION_DIGEST CHART_INPUT_HASH > record.json
  record.py chart-only STAGED_JSON GATE_JSON GATE_ATTESTATION_DIGEST CHART_INPUT_HASH
      a chart-only release: the latest release's published images, unchanged, with a new chart
  record.py refresh STAGED_JSON GATE_JSON GATE_ATTESTATION_DIGEST CHART_INPUT_HASH GUARD_VERDICT BASELINE_RECORD
      an OS/GeoIP refresh: also refresh_of (the original build's index: a refresh of a refresh names the same
      one), the guard's verdict (pass or manual), the DB-IP database and the .apk set of every platform; its
      certgen is the baseline's, never published by it

Refuses a gate that is not about exactly this staged record, and a gate with a check that did not pass.
revision.sh check-record checks the result; revision.sh reserve pushes it. Exit 0 ok, 1 refused, 2 usage.
"""
import json
import re
import sys

DIGEST = re.compile(r"^sha256:[0-9a-f]{64}$")


def die(msg):
    print(f"ERROR: {msg}", file=sys.stderr)
    sys.exit(1)


def image(part, name):
    if not DIGEST.match(part.get("index", "")) or not part.get("platforms"):
        die(f"the staged record has no {name} index and platforms")
    if sorted(part["platforms"]) != ["amd64", "arm64"] or not all(DIGEST.match(d) for d in part["platforms"].values()):
        die(f"the staged record's {name} is not exactly an amd64 and an arm64 digest: {part['platforms']}")
    return {"index_digest": part["index"], "platform_digests": part["platforms"], "staged_in": part["repository"]}


def main(argv):
    kind = argv[1] if len(argv) > 1 else ""
    if not (kind in ("build", "chart-only") and len(argv) == 6 or kind == "refresh" and len(argv) == 8):
        print(__doc__, file=sys.stderr)
        return 2
    staged = json.load(open(argv[2], encoding="utf-8"))
    gate = json.load(open(argv[3], encoding="utf-8"))
    attestation, chart_hash = argv[4], argv[5]
    if not DIGEST.match(attestation):
        die(f"the gate attestation digest {attestation!r} is no sha256 digest")
    if not re.fullmatch(r"[0-9a-f]{8,64}", chart_hash):
        die(f"the chart input hash {chart_hash!r} is not 8 to 64 hex digits")
    if gate.get("staged") != staged:
        die("the gate is not about this staged record")
    if not gate.get("checks") or any(c.get("result") != "success" for c in gate["checks"]):
        die("the gate has a check that did not pass")
    if "certgen" not in staged:
        die("the staged record has no certgen part")
    cg = staged["certgen"]
    controller = image(staged["controller"], "controller")
    record = {
        "kind": "build",
        "source_commit": staged["commit"],
        "controller_version": staged["controller_version"],
        "build_tag": staged["release_tag"],
        "index_digest": controller["index_digest"],
        "platform_digests": controller["platform_digests"],
        "staged_in": controller["staged_in"],
        "base": dict(image(staged["base"], "base"), version=staged["base"]["version"]),
        "certgen": dict(image(cg, "certgen"), tag=cg["tag"],
                        published_by_this_release=bool(cg["published_by_this_release"])),
        "go_image": staged["go_image"],
        "versions": staged["versions"],
        "geoip": staged["geoip"],
        "chart_input_hash": chart_hash,
        "gate_run_url": gate["run"],
        "gate_checks": [c["name"] for c in gate["checks"]],
        "gate_attestation_digest": attestation,
    }
    if kind == "chart-only":
        if record["certgen"]["published_by_this_release"]:
            die("a chart-only release never publishes a certgen")
        record["kind"] = "chart-only"
    if kind == "refresh":
        verdict, baseline = argv[6], json.load(open(argv[7], encoding="utf-8"))
        if verdict not in ("pass", "manual"):
            die(f"the refresh guard's verdict is {verdict!r}: only pass or manual is published")
        if record["certgen"]["published_by_this_release"]:
            die("a refresh never publishes a certgen")
        sets = staged.get("refresh", {}).get("apk_sets", {})
        if set(sets) != set(record["platform_digests"]) or not all(DIGEST.match(d) for d in sets.values()):
            die("the staged refresh has no .apk set for every platform")
        record.update({
            "kind": "refresh",
            "refresh_of": baseline["refresh_of"] if baseline.get("kind") == "refresh" else baseline["index_digest"],
            "refresh_baseline": staged["refresh"].get("baseline_n"),
            "guard_verdict": verdict,
            "dbip": {"release": staged["geoip"]["release"], "sha256": staged["geoip"]["sha256"]},
            "apk_set_digests": sets,
        })
    json.dump(record, sys.stdout, indent=2, sort_keys=True)
    print()
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
