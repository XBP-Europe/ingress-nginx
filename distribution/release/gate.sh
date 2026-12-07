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
# Predicate type: https://github.com/XBP-Europe/ingress-nginx/attestation/gate/v1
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

gate_referrers() { # REPO INDEX -> the digests of the gate attestations on INDEX
  oras discover "${ORAS[@]}" --format json "$1@$2" |
    jq -r --arg t "$TYPE" '.referrers[]? | select(.annotations["dev.sigstore.bundle.predicateType"] == $t) | .digest' | sort
}

attest() { # REPO INDEX PREDICATE
  if [ $# != 3 ] || ! is_digest "$2" || [ ! -s "$3" ]; then usage; fi
  jq -e --arg i "$2" '.staged.controller.index == $i and (.checks | length > 0) and all(.checks[]; .result == "success")' \
    "$3" >/dev/null || die "$3 is not a passed gate of $1@$2"
  local sign=(--yes "${NET[@]}") before after new
  if [ -n "${SIGN_KEY:-}" ]; then
    [ -n "${SIGNING_CONFIG:-}" ] || die "SIGN_KEY needs SIGNING_CONFIG"
    sign+=(--key "$SIGN_KEY" --signing-config "$SIGNING_CONFIG")
  fi
  before="$(gate_referrers "$1" "$2")"
  cosign attest "${sign[@]}" --type "$TYPE" --predicate "$3" "$1@$2" >/dev/null || die "cannot attest the gate on $1@$2"
  after="$(gate_referrers "$1" "$2")"
  new="$(comm -13 <(echo "$before") <(echo "$after") | grep -v '^$' || true)"
  [ "$(echo "$new" | grep -c .)" = 1 ] || die "cannot find the new gate attestation on $1@$2 (new: ${new:-none})"
  echo "$new"
}

verify() { # REPO INDEX
  if [ $# != 2 ] || ! is_digest "$2"; then usage; fi
  local signer=() out
  if [ -n "${VERIFY_KEY:-}" ]; then
    signer=(--key "$VERIFY_KEY" --insecure-ignore-tlog)
  elif [ -n "${VERIFY_IDENTITY:-}" ] && [ -n "${VERIFY_ISSUER:-}" ]; then
    signer=(--certificate-identity "$VERIFY_IDENTITY" --certificate-oidc-issuer "$VERIFY_ISSUER")
  else
    die "set VERIFY_KEY, or VERIFY_IDENTITY and VERIFY_ISSUER"
  fi
  out="$(cosign verify-attestation "${signer[@]}" "${NET[@]}" --type "$TYPE" "$1@$2" 2>/dev/null)" ||
    die "no valid gate attestation on $1@$2"
  # every verified attestation's statement; one must be about this index with every check a success
  python3 -I -c '
import base64, json, sys
index, typ = sys.argv[1], sys.argv[2]
for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    d = json.loads(line)
    st = json.loads(base64.b64decode(d["payload"])) if "payload" in d else d
    pred = st.get("predicate", {})
    if (st.get("predicateType") == typ and any(s.get("digest", {}).get("sha256") == index.split(":", 1)[1] for s in st.get("subject", []))
            and pred.get("staged", {}).get("controller", {}).get("index") == index
            and pred.get("checks") and all(c.get("result") == "success" for c in pred["checks"])):
        print(json.dumps(pred, indent=2, sort_keys=True))
        sys.exit(0)
sys.exit("no verified gate attestation is about " + index + " with every check passed")
' "$2" "$TYPE" <<<"$out" || die "the gate of $1@$2 does not hold"
}

[ $# -ge 1 ] || usage
cmd="$1"; shift
case "$cmd" in
  predicate) predicate "$@" ;;
  attest) attest "$@" ;;
  verify) verify "$@" ;;
  *) usage ;;
esac
exit
}
