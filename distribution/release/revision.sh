#!/usr/bin/env bash
# Release revision numbers and the release record (plan §6, §7 steps 3, 8, 9). One global N names every
# release (a build, an OS refresh or a chart-only change) and never resets:
#   N = 1 + max(REVISION_FLOOR, the highest N among the xbp-rev/* tags)
# REVISION_FLOOR (distribution/REVISION_FLOOR of the source commit, recorded at cutover) is the last number
# the private releases used, so it is never reused. A release reserves N by pushing the annotated,
# version-free tag xbp-rev/<N>, whose message is the release record (JSON). A tag push fails when the tag
# exists, so two releases running at once cannot take the same N: the loser recomputes and tries again.
#
#   revision.sh next REMOTE COMMIT                    the N a release of COMMIT would reserve now
#   revision.sh reserve REMOTE COMMIT RECORD.json     reserve N for COMMIT with that record; prints N. The
#                                                     record gets a unique "reservation" (id, workflow run)
#   revision.sh record REMOTE N                       the release record of xbp-rev/<N>
#   revision.sh state REMOTE N                        unreserved | reserved | published | abandoned |
#                                                     withdrawn (published: its controller-v*-xbp.<N> tag
#                                                     exists; the terminal tags win)
#   revision.sh abandon REMOTE N REASON               the terminal tag xbp-abandoned/<N> (reserved, never
#                                                     published); refused for a published or unreserved N
#   revision.sh published REMOTE N                    the release tag controller-<version>-xbp.<N> on the
#                                                     record's commit, pushed at the very end of a verified
#                                                     publish (it makes N published); again: no change
#   revision.sh withdraw REMOTE N REASON              the terminal tag xbp-withdrawn/<N> (published, then
#                                                     withdrawn, plan §7 step 9); refused for any other state
#   revision.sh check-record RECORD.json              the record has every field its kind needs
#
# REMOTE is a git remote or URL. In the release workflow the tags are pushed with the GitHub App's token:
# the tag rulesets let only the App create them, and make them immutable. Exit 0 ok, 1 refused, 2 usage.
{  # parsed as a whole before it runs: bash reads a script while executing it, and editing a running
   # script made it execute shifted code
set -euo pipefail
die() { echo "ERROR: $*" >&2; exit 1; }
usage() { sed -n '2,/^{  # parsed/p' "$0" | sed '$d; s/^# \{0,1\}//' >&2; exit 2; }
REPO="$(git rev-parse --show-toplevel 2>/dev/null || true)"   # check-record needs no clone
ATTEMPTS="${ATTEMPTS:-5}"

remote_tags() { # REMOTE PATTERN -> tag names
  git -C "$REPO" ls-remote --refs --tags "$1" "refs/tags/$2" | sed 's#.*refs/tags/##'
}
floor() { # COMMIT
  local f
  f="$(git -C "$REPO" show "$1:distribution/REVISION_FLOOR" 2>/dev/null)" ||
    die "no distribution/REVISION_FLOOR in ${1:0:12}: it is recorded at cutover (plan §11); no release before"
  f="$(printf '%s\n' "$f" | grep -v '^[[:space:]]*#' | tr -d '[:space:]')"
  [[ "$f" =~ ^[0-9]+$ ]] || die "distribution/REVISION_FLOOR of ${1:0:12} is no number"
  echo "$f"
}
next() { # REMOTE COMMIT
  local fl max
  fl="$(floor "$2")"
  max="$(remote_tags "$1" 'xbp-rev/*' | sed -n 's#^xbp-rev/\([0-9]\{1,\}\)$#\1#p' | sort -n | tail -1)"
  echo $(( (${max:-0} > fl ? ${max:-0} : fl) + 1 ))
}
check_record() { # FILE
  python3 -I - "$1" <<'PY'
import json, re, sys
try:
    r = json.load(open(sys.argv[1]))
except Exception as e:
    sys.exit(f"not JSON: {e}")
digest = re.compile(r"sha256:[0-9a-f]{64}")
need = {
    "kind": lambda v: v in ("build", "refresh", "chart-only"),
    "source_commit": lambda v: isinstance(v, str) and re.fullmatch(r"[0-9a-f]{40}", v),
    "controller_version": lambda v: isinstance(v, str) and re.fullmatch(r"v\d+\.\d+\.\d+", v),
    "index_digest": lambda v: isinstance(v, str) and digest.fullmatch(v),
    "platform_digests": lambda v: isinstance(v, dict) and v and all(digest.fullmatch(d) for d in v.values()),
    "chart_input_hash": lambda v: isinstance(v, str) and re.fullmatch(r"[0-9a-f]{8,64}", v),
    "certgen": lambda v: isinstance(v, dict) and digest.fullmatch(v.get("index_digest", ""))
               and v.get("published_by_this_release") in (True, False),
    "gate_run_url": lambda v: isinstance(v, str) and v.startswith("https://"),
    "gate_attestation_digest": lambda v: isinstance(v, str) and digest.fullmatch(v),
}
if r.get("kind") == "refresh":
    need["refresh_of"] = lambda v: isinstance(v, str) and digest.fullmatch(v)
    need["guard_verdict"] = lambda v: v in ("pass", "manual")
    need["apk_set_digests"] = lambda v: isinstance(v, dict) and set(v) == set(r.get("platform_digests", {}))
    need["dbip"] = lambda v: isinstance(v, dict) and re.fullmatch(r"[0-9a-f]{64}", v.get("sha256", ""))
bad = [k for k, ok in need.items() if k not in r or not ok(r[k])]
if r.get("kind") == "refresh" and r.get("certgen", {}).get("published_by_this_release"):
    bad.append("certgen (a refresh never publishes a new certgen)")
if bad:
    sys.exit("record lacks or has a wrong: " + ", ".join(bad))
PY
}
is_n() { [[ "$1" =~ ^[0-9]+$ ]]; }
push_tag() { # REMOTE NAME COMMIT MESSAGE_FILE: an annotated tag object, made without a local ref (concurrent
             # releases in one clone do not collide), pushed, and owned only if the remote tag is that very
             # object: pushing an object identical to an existing tag is a no-op git reports as success
  local obj
  obj="$( { printf 'object %s\ntype commit\ntag %s\ntagger %s\n\n' "$3" "$2" "$(git -C "$REPO" var GIT_COMMITTER_IDENT)"
            cat "$4"; } | git -C "$REPO" mktag)" || die "cannot make the tag object $2"
  git -C "$REPO" push -q "$1" "$obj:refs/tags/$2" 2>/dev/null || return 1
  [ "$(git -C "$REPO" ls-remote --refs --tags "$1" "refs/tags/$2" | cut -f1)" = "$obj" ]
}
state() { # REMOTE N
  local tags
  tags="$(remote_tags "$1" "*")"
  if grep -qx "xbp-withdrawn/$2" <<< "$tags"; then echo withdrawn
  elif grep -qx "xbp-abandoned/$2" <<< "$tags"; then echo abandoned
  elif grep -qE "^controller-v[0-9.]+-xbp\.$2\$" <<< "$tags"; then echo published
  elif grep -qx "xbp-rev/$2" <<< "$tags"; then echo reserved
  else echo unreserved; fi
}

cmd="${1:-}"; shift || true
[ "$cmd" = check-record ] || [ -n "$REPO" ] || die "revision.sh $cmd runs inside a clone of the repository"
case "$cmd" in
  next)
    [ $# = 2 ] || usage
    c="$(git -C "$REPO" rev-parse -q --verify "$2^{commit}")" || die "no commit $2"
    next "$1" "$c" ;;
  reserve)
    [ $# = 3 ] || usage
    c="$(git -C "$REPO" rev-parse -q --verify "$2^{commit}")" || die "no commit $2"
    check_record "$3" || die "release record $3 refused"
    [ "$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["source_commit"])' "$3")" = "$c" ] ||
      die "the record's source_commit is not $c"
    # a unique reservation id in the record: no two reservations can make the same tag object
    msg="$(git -C "$REPO" rev-parse --git-dir)/XBP_RESERVATION_$$"
    python3 -I - "$3" "${GITHUB_RUN_ID:-}" "${GITHUB_RUN_ATTEMPT:-}" > "$msg" <<'PY'
import json, sys, uuid
r = json.load(open(sys.argv[1]))
r["reservation"] = {"id": str(uuid.uuid4()), "run_id": sys.argv[2] or None, "run_attempt": sys.argv[3] or None}
print(json.dumps(r, indent=2, sort_keys=True))
PY
    trap 'rm -f "$msg"' EXIT
    for attempt in $(seq 1 "$ATTEMPTS"); do
      n="$(next "$1" "$c")"
      if push_tag "$1" "xbp-rev/$n" "$c" "$msg"; then echo "$n"; exit 0; fi
      echo "xbp-rev/$n was taken (attempt $attempt of $ATTEMPTS): recomputing" >&2
      sleep "$attempt"
    done
    die "no revision reserved after $ATTEMPTS attempts" ;;
  record)
    if [ $# != 2 ] || ! is_n "$2"; then usage; fi
    git -C "$REPO" fetch -q --no-tags "$1" "+refs/tags/xbp-rev/$2:refs/xbp-record/$2" 2>/dev/null ||
      die "no xbp-rev/$2 on $1"
    git -C "$REPO" for-each-ref --format='%(contents)' "refs/xbp-record/$2"
    git -C "$REPO" update-ref -d "refs/xbp-record/$2" ;;
  state) if [ $# != 2 ] || ! is_n "$2"; then usage; fi; state "$@" ;;
  abandon)
    if [ $# != 3 ] || ! is_n "$2" || [ -z "$3" ]; then usage; fi
    s="$(state "$1" "$2")"
    [ "$s" = reserved ] || die "xbp-rev/$2 is $s: only a reserved, unpublished revision can be abandoned"
    git -C "$REPO" fetch -q --no-tags "$1" "+refs/tags/xbp-rev/$2:refs/xbp-record/$2" || die "cannot fetch xbp-rev/$2"
    c="$(git -C "$REPO" rev-parse "refs/xbp-record/$2^{commit}")"; git -C "$REPO" update-ref -d "refs/xbp-record/$2"
    printf '%s\n' "$3" > "$(git -C "$REPO" rev-parse --git-dir)/XBP_ABANDON_MSG"
    push_tag "$1" "xbp-abandoned/$2" "$c" "$(git -C "$REPO" rev-parse --git-dir)/XBP_ABANDON_MSG" ||
      die "push of xbp-abandoned/$2 refused"
    rm -f "$(git -C "$REPO" rev-parse --git-dir)/XBP_ABANDON_MSG"
    echo "xbp-abandoned/$2" ;;
  published)
    if [ $# != 2 ] || ! is_n "$2"; then usage; fi
    s="$(state "$1" "$2")"
    case "$s" in reserved|published) ;; *) die "xbp-rev/$2 is $s: only a reserved revision gets published" ;; esac
    git -C "$REPO" fetch -q --no-tags "$1" "+refs/tags/xbp-rev/$2:refs/xbp-record/$2" || die "cannot fetch xbp-rev/$2"
    c="$(git -C "$REPO" rev-parse "refs/xbp-record/$2^{commit}")"
    v="$(git -C "$REPO" for-each-ref --format='%(contents)' "refs/xbp-record/$2" |
      python3 -I -c 'import json, sys; print(json.load(sys.stdin)["controller_version"])')" || die "xbp-rev/$2 has no record"
    git -C "$REPO" update-ref -d "refs/xbp-record/$2"
    tag="controller-$v-xbp.$2"
    have="$(git -C "$REPO" ls-remote --tags "$1" "refs/tags/$tag^{}" "refs/tags/$tag" | sort | head -1 | cut -f1)"
    if [ -n "$have" ]; then
      peeled="$(git -C "$REPO" ls-remote --tags "$1" "refs/tags/$tag^{}" | cut -f1)"
      [ "${peeled:-$have}" = "$c" ] || die "$tag exists on ${peeled:-$have}, not on $c"
      echo "$tag"; exit 0
    fi
    printf 'release %s: %s, published\n' "$2" "$v" > "$(git -C "$REPO" rev-parse --git-dir)/XBP_PUBLISHED_MSG"
    push_tag "$1" "$tag" "$c" "$(git -C "$REPO" rev-parse --git-dir)/XBP_PUBLISHED_MSG" || die "push of $tag refused"
    rm -f "$(git -C "$REPO" rev-parse --git-dir)/XBP_PUBLISHED_MSG"
    echo "$tag" ;;
  withdraw)
    if [ $# != 3 ] || ! is_n "$2" || [ -z "$3" ]; then usage; fi
    s="$(state "$1" "$2")"
    [ "$s" = published ] || die "xbp-rev/$2 is $s: only a published revision can be withdrawn"
    git -C "$REPO" fetch -q --no-tags "$1" "+refs/tags/xbp-rev/$2:refs/xbp-record/$2" || die "cannot fetch xbp-rev/$2"
    c="$(git -C "$REPO" rev-parse "refs/xbp-record/$2^{commit}")"; git -C "$REPO" update-ref -d "refs/xbp-record/$2"
    printf '%s\n' "$3" > "$(git -C "$REPO" rev-parse --git-dir)/XBP_WITHDRAW_MSG"
    push_tag "$1" "xbp-withdrawn/$2" "$c" "$(git -C "$REPO" rev-parse --git-dir)/XBP_WITHDRAW_MSG" ||
      die "push of xbp-withdrawn/$2 refused"
    rm -f "$(git -C "$REPO" rev-parse --git-dir)/XBP_WITHDRAW_MSG"
    echo "xbp-withdrawn/$2" ;;
  check-record) [ $# = 1 ] || usage; check_record "$1" && echo "record ok" ;;
  *) usage ;;
esac
exit
}
