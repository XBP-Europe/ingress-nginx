#!/usr/bin/env bash
# Tests of the daily check's tracking issue (track-findings.sh) against a stub gh (the open issue from a
# fixture, every write recorded):
#   - no findings: nothing without an issue, the issue closed with one; findings without an issue: one opened;
#   - the same findings: no write; read differently (a branch's commit, a published image's source commit,
#     CRLF from the web UI): the list replaced, no comment, label kept; code-scanning alerts under new numbers:
#     the list replaced and a comment naming the alerts now and before, label kept;
#   - a new finding (a line, one more branch, one more alert of a rule in a file, an alert of another rule):
#     list, comment naming it, label dropped (and not dropped when it is not there); alerts renumbered the
#     same day are named under new numbers, not as new; only gone: list and comment, label kept;
#   - DRY_RUN writes nothing.
#
#   distribution/ci/test-track-findings.sh
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
export GITHUB_REPOSITORY=o/r GITHUB_RUN_ID=42 FIX="$T/fix"
mkdir -p "$T/bin" "$FIX"
cat > "$T/bin/gh" <<'STUB'
#!/usr/bin/env bash
# gh issue list: $FIX/number; gh issue view: $FIX/issue.json; create|comment|edit|close: one line each in
# $FIX/writes (create, close, body, comment, unlabel), a comment's text in $FIX/comment
[ "$1" = issue ] || exit 2
case "$2" in
  list) cat "$FIX/number" ;;
  view) cat "$FIX/issue.json" ;;
  create|close) echo "$2" >> "$FIX/writes" ;;
  comment) echo comment >> "$FIX/writes"; while [ $# -gt 0 ] && [ "$1" != --body-file ]; do shift; done; cat "$2" > "$FIX/comment" ;;
  edit) case " $* " in *" --remove-label acknowledged "*) echo unlabel ;; *" --body-file "*) echo body ;; *) echo "edit?" ;; esac >> "$FIX/writes" ;;
  *) exit 2 ;;
esac
STUB
chmod +x "$T/bin/gh"; export PATH="$T/bin:$PATH"

cs() { printf -- '- [#%s](https://github.com/o/r/security/code-scanning/%s) zizmor zizmor/%s: %s\n' "$1" "$1" "$2" "$3"; }
OR=.github/workflows/os-refresh.yml
# shellcheck disable=SC2016  # the backquotes are Markdown
findings() { # [ROUND...]: the findings, variants by name
  local v=" $* " main="65e3f809f"
  case "$v" in *" moved "*) main="0123abcde" ;; esac
  printf '### main, release-v1.15 (`%s`)\n\n' "$main"
  echo '- chainguard-forks/ingress-nginx controller-v1.15.20 is out (we pin controller-v1.15.19)'
  case "$v" in *" line "*) echo '- nginx 1.31.12 is out (we pin 1.31.11)' ;; esac
  case "$v" in *" mainline "*) printf '\n### main (`0123abcde`)\n\n- nginx 1.31.12 is out (we pin 1.31.11)\n' ;; esac
  printf '\n### Published ghcr.io/o/controller:v1 (`sha256:aa`, built from `65e3f809f`)\n\n'
  case "$v" in *" rebuilt "*) echo '- source 0123abcde: CVE-2026-85280 go-openapi/swag' ;; *) echo '- source 65e3f809f: CVE-2026-85280 go-openapi/swag' ;; esac
  printf '\n### Code scanning (open alerts)\n\n'
  case "$v" in
    *" renumbered "*) cs 48 "secrets-inherit (warning)" "$OR"; cs 49 "self-repository (note)" "$OR" ;;
    *) cs 3 "secrets-inherit (warning)" "$OR"; cs 4 "self-repository (note)" "$OR" ;;
  esac
  case "$v" in *" gone "*) ;; *) cs 5 "self-repository (note)" .github/workflows/nightly.yml ;; esac
  case "$v" in *" second "*) cs 50 "self-repository (note)" "$OR" ;; esac
  case "$v" in *" otherrule "*) cs 51 "unpinned-uses (high)" "$OR" ;; esac
  return 0
}
issue() { # NUMBER|- LABELLED(yes|no) CRLF(yes|no) [ROUND...]: the open issue (none: -) with these findings
  local n="$1" l="$2" crlf="$3"; shift 3
  rm -f "$FIX/writes" "$FIX/comment"
  if [ "$n" = - ]; then : > "$FIX/number"; return; fi
  echo "$n" > "$FIX/number"
  local body; body="$(printf 'Intro.\n\n<!-- findings -->\n%s\n<!-- /findings -->\n\nFooter.\n' "$(findings "$@")")"
  [ "$crlf" = yes ] && body="$(printf '%s' "$body" | sed 's/$/\r/')"
  jq -n --arg b "$body" --arg l "$l" '{body: $b, labels: (if $l == "yes" then [{name: "acknowledged"}] else [] end)}' > "$FIX/issue.json"
}
pass=0; fail=0
check() { # NAME WRITES COMMENT_GREP|- [ROUND...] (env from CHECK_ENV): the writes in order, joined by ","
  local name="$1" want="$2" pat="$3" rc=0 got; shift 3
  if [ "$*" = none ]; then : > "$T/findings"; else findings "$@" > "$T/findings"; fi
  env ${CHECK_ENV:+"$CHECK_ENV"} "$HERE/track-findings.sh" "$T/findings" > "$T/out" 2>&1 || rc=$?
  got="$(paste -sd, "$FIX/writes" 2>/dev/null || true)"
  if [ "$rc" -eq 0 ] && [ "$got" = "$want" ] && { [ "$pat" = - ] || grep -qE -- "$pat" "$FIX/comment" 2>/dev/null; }; then
    pass=$((pass + 1)); echo "ok:   $name"
  else
    fail=$((fail + 1)); echo "FAIL: $name (exit $rc, writes '$got', want '$want'${pat:+, comment /$pat/})"; sed 's/^/      /' "$T/out"
    [ -f "$FIX/comment" ] && sed 's/^/      comment: /' "$FIX/comment"
  fi
}
absent() { # ERE NAME: the last check's comment has no line matching ERE
  if grep -qE -- "$1" "$FIX/comment"; then fail=$((fail + 1)); echo "FAIL: $2"; else pass=$((pass + 1)); echo "ok:   $2"; fi
}
named() { # ERE NAME: the last check's comment has a line matching ERE
  if grep -qE -- "$1" "$FIX/comment"; then pass=$((pass + 1)); echo "ok:   $2"; else fail=$((fail + 1)); echo "FAIL: $2"; fi
}
in_new() { # ERE NAME: the last check's comment lists no line matching ERE under "New:"
  if grep -qE -- "$1" < <(awk '$0 == "New:" { f = 1; next } /^$/ { f = 0 } f' "$FIX/comment"); then
    fail=$((fail + 1)); echo "FAIL: $2"; else pass=$((pass + 1)); echo "ok:   $2"; fi
}
nocomment() { # NAME: the last check wrote no comment
  if [ -f "$FIX/comment" ]; then fail=$((fail + 1)); echo "FAIL: $1"; else pass=$((pass + 1)); echo "ok:   $1"; fi
}

issue - no no;                   check "no findings, no issue: nothing" "" - none
issue 80 yes no;                 check "no findings, an open issue: closed" "close" - none
issue - no no;                   check "findings, no issue: opened" "create" - base
issue 80 yes no base;            check "the same findings: nothing" "" - base
issue 80 yes no base;            check "a branch at another commit: list only" "body" - moved
nocomment                                 "a branch at another commit: no comment"
issue 80 yes no base;            check "a published image rebuilt from another commit: list only" "body" - rebuilt
issue 80 yes no base;            check "alerts under new numbers: list and comment, label kept" "body,comment" '^Now:$' renumbered
absent '^New:$' "alerts under new numbers: nothing called new"
named '^- Code scanning: \[#48\]' "the comment names the new number #48"
named '^- Code scanning: \[#4\]' "the comment names the old number #4"
absent '#5\]' "the comment leaves out the unchanged alert #5"
issue 80 yes no renumbered;      check "alerts back under the old numbers: list and comment" "body,comment" '^Before:$' base
issue 80 yes yes base;           check "a body saved with CRLF: nothing" "" - base
issue 80 yes no base;            check "a new line: label dropped" "body,comment,unlabel" '^New:$' line
issue 80 no no base;             check "a new line, issue not acknowledged: no unlabel" "body,comment" '^- main: nginx 1.31.12' line
issue 80 yes no mainline;        check "a finding on one more branch: new" "body,comment,unlabel" '^- release-v1.15: nginx 1.31.12' line
absent '^- main: nginx' "only the branch's finding is new"
issue 80 yes no base;            check "one more alert of a rule in a file: new, the new alert named" "body,comment,unlabel" '^- Code scanning: \[#50\]' second
absent '#4\]' "the comment names only the new alert"
issue 80 yes no base;            check "renumbered plus one more alert: only that one is new" "body,comment,unlabel" '^- Code scanning: \[#50\]' renumbered second
in_new '#(48|49)\]' "renumbered alerts are not called new"
named 'under new numbers' "renumbered alerts named as such beside the new one"
issue 80 yes no base;            check "renumbered plus another new finding: both in the comment" "body,comment,unlabel" '^- main: nginx 1.31.12' renumbered line
named '^- Code scanning: \[#48\]' "the renumbered alert #48 named beside the new finding"
named '^- Code scanning: \[#3\]' "its number before (#3) named too"
in_new 'Code scanning' "no code-scanning alert called new"
issue 80 yes no base;            check "an alert of another rule: new" "body,comment,unlabel" 'unpinned-uses' otherrule
issue 80 yes no base;            check "an alert gone: comment, label kept" "body,comment" '^Gone:$' gone
issue 80 yes no base second;     check "one of two alerts of a rule gone (renumbered): comment, label kept" "body,comment" '^Gone:$' renumbered
issue 80 yes no base;            CHECK_ENV="DRY_RUN=1" check "DRY_RUN: no write" "" - line

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
