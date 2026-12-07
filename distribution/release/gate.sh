#!/usr/bin/env bash
# The gate of a release (plan §7 step 2): an attestation on the staged controller index that the staged build
# passed every check of the gate, signed like everything else the release makes, and its verification, which
# the reservation of the release number and the publication require. A gate that did not pass has no
# attestation: the predicate refuses a check that did not succeed.
#
#   gate.sh predicate STAGED_JSON NAME=RESULT...  the gate predicate (JSON) on stdout: the staged record (commit,
#                                                 tag, every digest), each check with its result (all success),
#                                                 and the run (GITHUB_SERVER_URL, GITHUB_REPOSITORY,
#                                                 GITHUB_RUN_ID, GITHUB_RUN_ATTEMPT)
#   gate.sh attest REPO INDEX PREDICATE           the attestation on the controller index INDEX, for that index
#                                                 only; prints the attestation's digest (for the release record)
#   gate.sh verify REPO INDEX                     a gate attestation on INDEX from the expected signer, about
#                                                 that index, every check a success; prints its predicate
#
# The chart gate (plan §7 step 4) binds the release chart to the staged controller index the same way:
#   gate.sh chart-predicate N RECORD CHART_REPO CHART_VERSION CHART_DIGEST IMAGE...
#                                                 the chart predicate: release N, the record's commit and
#                                                 index, the staged chart by digest, the images it renders
#   gate.sh chart-attest REPO INDEX PREDICATE     on the controller index INDEX of that record; prints the
#                                                 attestation's digest
#   gate.sh chart-verify REPO INDEX N             a chart attestation on INDEX for release N from the expected
#                                                 signer; prints its predicate (recovery reuses its chart)
#
# Predicate types: https://github.com/XBP-Europe/ingress-nginx/attestation/gate/v1 and .../chart/v1
# Signing as stage.sh: keyless by default, or SIGN_KEY=FILE and SIGNING_CONFIG=FILE (the tests). Verifying
# as registry.sh: VERIFY_KEY=FILE, or VERIFY_IDENTITY and VERIFY_ISSUER. REGISTRY_PLAIN_HTTP=1: a local test
# registry. Needs cosign, oras (distribution/registry/fetch-tools.sh), jq, python3. Exit 0 ok, 1 failed,
# 2 usage.
{  # parsed as a whole before it runs: bash reads a script while executing it, and editing a running
   # script made it execute shifted code
set -euo pipefail
die() { echo "ERROR: $*" >&2; exit 1; }
usage() { sed -n '2,/^{  # parsed/p' "$0" | sed '$d; s/^# \{0,1\}//' >&2; exit 2; }
for t in cosign oras jq python3; do command -v "$t" >/dev/null || die "missing tool: $t"; done
TYPE=https://github.com/XBP-Europe/ingress-nginx/attestation/gate/v1
CHART_TYPE=https://github.com/XBP-Europe/ingress-nginx/attestation/chart/v1
ORAS=(); NET=()
if [ "${REGISTRY_PLAIN_HTTP:-0}" = 1 ]; then ORAS=(--plain-http); NET=(--allow-http-registry); fi
is_digest() { [[ "$1" =~ ^sha256:[0-9a-f]{64}$ ]]; }

predicate() { # STAGED_JSON NAME=RESULT...
  if [ $# -lt 2 ] || [ ! -s "$1" ]; then usage; fi
  python3 -I - "$@" <<'PREDICATE'
import json, os, sys
staged = json.load(open(sys.argv[1], encoding="utf-8"))
for k in ("commit", "release_tag", "controller", "base"):
    if k not in staged:
        sys.exit(f"{sys.argv[1]} is no staged record (no {k})")
checks = []
for arg in sys.argv[2:]:
    name, sep, result = arg.rpartition("=")
    if not sep or not name:
        sys.exit(f"not NAME=RESULT: {arg!r}")
    if result != "success":
        sys.exit(f"the check {name!r} did not pass ({result}): no gate attestation")
    checks.append({"name": name, "result": result})
e = os.environ
missing = [k for k in ("GITHUB_SERVER_URL", "GITHUB_REPOSITORY", "GITHUB_RUN_ID", "GITHUB_RUN_ATTEMPT") if not e.get(k)]
if missing:
    sys.exit(f"not set: {' '.join(missing)}")
run = f"{e['GITHUB_SERVER_URL']}/{e['GITHUB_REPOSITORY']}/actions/runs/{e['GITHUB_RUN_ID']}/attempts/{e['GITHUB_RUN_ATTEMPT']}"
print(json.dumps({"staged": staged, "checks": checks, "run": run}, indent=2, sort_keys=True))
PREDICATE
}

referrers_of() { # TYPE REPO INDEX -> the digests of the TYPE attestations on INDEX
  oras discover "${ORAS[@]}" --format json "$2@$3" |
    jq -r --arg t "$1" '.referrers[]? | select(.annotations["dev.sigstore.bundle.predicateType"] == $t) | .digest' | sort
}

attest_as() { # TYPE REPO INDEX PREDICATE: the attestation; prints its digest
  local sign=(--yes "${NET[@]}") before after new
  if [ -n "${SIGN_KEY:-}" ]; then
    [ -n "${SIGNING_CONFIG:-}" ] || die "SIGN_KEY needs SIGNING_CONFIG"
    sign+=(--key "$SIGN_KEY" --signing-config "$SIGNING_CONFIG")
  fi
  before="$(referrers_of "$1" "$2" "$3")"
  cosign attest "${sign[@]}" --type "$1" --predicate "$4" "$2@$3" >/dev/null || die "cannot attest $1 on $2@$3"
  after="$(referrers_of "$1" "$2" "$3")"
  new="$(comm -13 <(echo "$before") <(echo "$after") | grep -v '^$' || true)"
  [ "$(echo "$new" | grep -c .)" = 1 ] || die "cannot find the new attestation on $2@$3 (new: ${new:-none})"
  echo "$new"
}

verified_as() { # TYPE REPO INDEX CHECK: the predicate of a verified TYPE attestation on INDEX for which the
                # python expression CHECK (over pred, index and n) holds
  local signer=() out
  if [ -n "${VERIFY_KEY:-}" ]; then
    signer=(--key "$VERIFY_KEY" --insecure-ignore-tlog)
  elif [ -n "${VERIFY_IDENTITY:-}" ] && [ -n "${VERIFY_ISSUER:-}" ]; then
    signer=(--certificate-identity "$VERIFY_IDENTITY" --certificate-oidc-issuer "$VERIFY_ISSUER")
  else
    die "set VERIFY_KEY, or VERIFY_IDENTITY and VERIFY_ISSUER"
  fi
  out="$(cosign verify-attestation "${signer[@]}" "${NET[@]}" --type "$1" "$2@$3" 2>/dev/null)" ||
    die "no valid $1 attestation on $2@$3"
  python3 -I -c '
import base64, json, sys
typ, index, check, n = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    d = json.loads(line)
    st = json.loads(base64.b64decode(d["payload"])) if "payload" in d else d
    pred = st.get("predicate", {})
    if (st.get("predicateType") == typ
            and any(s.get("digest", {}).get("sha256") == index.split(":", 1)[1] for s in st.get("subject", []))
            and eval(check, {}, {"pred": pred, "index": index, "n": n})):
        print(json.dumps(pred, indent=2, sort_keys=True))
        sys.exit(0)
sys.exit("no verified attestation on " + index + " holds")
' "$1" "$3" "$4" "${5:-}" <<<"$out"
}

attest() { # REPO INDEX PREDICATE
  if [ $# != 3 ] || ! is_digest "$2" || [ ! -s "$3" ]; then usage; fi
  jq -e --arg i "$2" '.staged.controller.index == $i and (.checks | length > 0) and all(.checks[]; .result == "success")' \
    "$3" >/dev/null || die "$3 is not a passed gate of $1@$2"
  attest_as "$TYPE" "$@"
}

verify() { # REPO INDEX
  if [ $# != 2 ] || ! is_digest "$2"; then usage; fi
  verified_as "$TYPE" "$1" "$2" \
    'pred.get("staged", {}).get("controller", {}).get("index") == index and pred.get("checks") and all(c.get("result") == "success" for c in pred["checks"])' ||
    die "the gate of $1@$2 does not hold"
}

chart_predicate() { # N RECORD CHART_REPO CHART_VERSION CHART_DIGEST IMAGE...
  if [ $# -lt 6 ] || ! [[ "$1" =~ ^[0-9]+$ ]] || [ ! -s "$2" ] || ! is_digest "$5"; then usage; fi
  local n="$1" rec="$2" repo="$3" ver="$4" d="$5"; shift 5
  python3 -I - "$n" "$rec" "$repo" "$ver" "$d" "$@" <<'CHART'
import json, os, sys
n, rec, repo, ver, digest, images = int(sys.argv[1]), json.load(open(sys.argv[2])), sys.argv[3], sys.argv[4], sys.argv[5], sys.argv[6:]
e = os.environ
run = f"{e['GITHUB_SERVER_URL']}/{e['GITHUB_REPOSITORY']}/actions/runs/{e['GITHUB_RUN_ID']}/attempts/{e['GITHUB_RUN_ATTEMPT']}"
print(json.dumps({"n": n, "source_commit": rec["source_commit"], "index_digest": rec["index_digest"],
                  "chart": {"repository": repo, "version": ver, "digest": digest}, "images": sorted(images),
                  "run": run}, indent=2, sort_keys=True))
CHART
}

chart_attest() { # REPO INDEX PREDICATE
  if [ $# != 3 ] || ! is_digest "$2" || [ ! -s "$3" ]; then usage; fi
  jq -e --arg i "$2" '.index_digest == $i and (.chart.digest | test("^sha256:[0-9a-f]{64}$")) and (.images | length > 0)' \
    "$3" >/dev/null || die "$3 is no chart predicate for $1@$2"
  attest_as "$CHART_TYPE" "$@"
}

chart_verify() { # REPO INDEX N
  if [ $# != 3 ] || ! is_digest "$2" || ! [[ "$3" =~ ^[0-9]+$ ]]; then usage; fi
  verified_as "$CHART_TYPE" "$1" "$2" 'pred.get("index_digest") == index and str(pred.get("n")) == n' "$3" ||
    die "no chart of release $3 is bound to $1@$2"
}

[ $# -ge 1 ] || usage
cmd="$1"; shift
case "$cmd" in
  predicate) predicate "$@" ;;
  attest) attest "$@" ;;
  verify) verify "$@" ;;
  chart-predicate) chart_predicate "$@" ;;
  chart-attest) chart_attest "$@" ;;
  chart-verify) chart_verify "$@" ;;
  *) usage ;;
esac
exit
}
