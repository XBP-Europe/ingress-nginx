#!/bin/sh
# xbp: install the Alpine packages one architecture takes from edge until its own v3.25 builder publishes them.
#
#   apk-overrides.sh ARCH OVERRIDES
#
# For each line "ARCH NAME VERSION CHECKSUM" of OVERRIDES for this ARCH whose NAME is installed at an older VERSION:
# install NAME=VERSION from Alpine edge's main repository (signed by Alpine's keys, which the image trusts); then
# check that each installed package is that exact build (its Q1 checksum), that nothing else changed, and put
# /etc/apk/world back as it was: no version pin, so the release's own repository takes over as soon as it has
# VERSION or a newer one, and `apk upgrade` (the controller's build, a refresh: it never downgrades) keeps the
# package until then. A line whose package is already at VERSION or newer does nothing and says it can go.
# APK, APK_DB, APK_WORLD and EDGE_REPO: the tests' stubs. Exit 0 ok, 1 an override that did not apply as written,
# 2 usage.
set -eu
APK="${APK:-apk}"; DB="${APK_DB:-/lib/apk/db/installed}"; WORLD="${APK_WORLD:-/etc/apk/world}"
EDGE="${EDGE_REPO:-https://dl-cdn.alpinelinux.org/alpine/edge/main}"
die() { echo "apk-overrides: ERROR: $*" >&2; exit 1; }
if [ $# -ne 2 ] || [ ! -r "$2" ]; then echo "usage: apk-overrides.sh ARCH OVERRIDES" >&2; exit 2; fi
arch="$1"; file="$2"
field() { # NAME LETTER -> that field of NAME's entry in apk's database (empty: not installed)
  awk -v p="P:$1" -v f="$2:" 'BEGIN { RS = ""; FS = "\n" }
    { hit = 0; val = ""; for (i = 1; i <= NF; i++) { if ($i == p) hit = 1; if (index($i, f) == 1) val = substr($i, 3) }
      if (hit) { print val; exit } }' "$DB"
}
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
: > "$T/lines"; want=""
while read -r a name ver sum rest; do
  case "$a" in ''|'#'*) continue ;; esac
  { [ -n "$sum" ] && [ -z "$rest" ]; } || die "malformed line: $a $name $ver $sum $rest"
  [ "$a" = "$arch" ] || continue
  cur="$(field "$name" V)"
  [ -n "$cur" ] || die "$name is not installed"
  if [ "$("$APK" version -t "$cur" "$ver")" = "<" ]; then
    echo "$name $ver $sum" >> "$T/lines"; want="$want $name=$ver"
  else
    echo "apk-overrides: $name $cur is already $ver or newer: its line for $arch can go"
  fi
done < "$file"
if [ -z "$want" ]; then echo "apk-overrides: nothing to override on $arch"; exit 0; fi
cp "$WORLD" "$T/world"
"$APK" info -v | sort > "$T/before"
# shellcheck disable=SC2086 # one word per package
"$APK" add --no-cache --repository "$EDGE" $want
cp "$T/world" "$WORLD"
"$APK" info -v | sort > "$T/after"
# exactly the overridden packages changed: the new name-version lines are theirs, the removed ones their old versions
awk '{ print $1 "-" $2 }' "$T/lines" | sort > "$T/want-new"
comm -13 "$T/before" "$T/after" > "$T/new"
cmp -s "$T/new" "$T/want-new" || die "not exactly the overrides were installed: $(tr '\n' ' ' < "$T/new")"
awk '{ print $1 }' "$T/lines" | sort > "$T/want-gone"
comm -23 "$T/before" "$T/after" | sed 's/-[^-]*-r[0-9]*$//' | sort > "$T/gone"
cmp -s "$T/gone" "$T/want-gone" || die "packages other than the overrides changed: $(tr '\n' ' ' < "$T/gone")"
while read -r name ver sum; do
  got="$(field "$name" C)"
  [ "$got" = "$sum" ] || die "$name $ver is another build than the line names (checksum $got, not $sum)"
  echo "apk-overrides: $name $ver from Alpine edge on $arch ($sum)"
done < "$T/lines"
