#!/usr/bin/env bash
# Whether a chart-only release of COMMIT may ship the images of the release made from BASE (release.yml,
# mode chart-only; BASE is the latest release's source commit): only when nothing between them reaches the
# images. Then its notes and OpenVEX document (changes.py) list every commit since that release, and the next
# build lists the commits after it: no change is left to a release whose images do not have it.
#
#   chart-only.sh BASE COMMIT     exit 0: COMMIT descends from BASE and every file a commit since BASE changes
#                                 is the chart's (charts/ingress-nginx, distribution/chart,
#                                 distribution/chart-multiplier) or never reaches the images (docs, tests, CI
#                                 and release tooling); else exit 1 with the files that do: make a build, or cut
#                                 the chart-only release from a release branch at BASE with only the chart change
#
# Every commit counts, not the difference: the notes list a change that was reverted since, with its fixes. The
# image build contexts (rootfs/, images/) count whole, tests and docs in them too (rootfs/Dockerfile copies all
# of rootfs/etc). A file not named here counts as reaching the images: a mistake refuses a chart-only release,
# never lets one through. Runs in the repository of the current directory (the checkout). Needs git. Exit 0 ok, 1 refused or
# an error, 2 usage.
{  # parsed as a whole before it runs: bash reads a script while executing it, and editing a running
   # script made it execute shifted code
set -euo pipefail
die() { echo "ERROR: $*" >&2; exit 1; }
[ $# = 2 ] || { sed -n '2,/^{  # parsed/p' "$0" | sed '$d; s/^# \{0,1\}//' >&2; exit 2; }
base="$(git rev-parse -q --verify "$1^{commit}")" || die "no commit $1"
commit="$(git rev-parse -q --verify "$2^{commit}")" || die "no commit $2"
git merge-base --is-ancestor "$base" "$commit" ||
  die "${commit:0:12} does not descend from ${base:0:12} (the history was rewritten): a build"

# the list first: a failing git refuses (a process substitution's exit status is not checked)
files="$(git log --no-merges --no-renames --format= --name-only "$base..$commit")" ||
  die "git log ${base:0:12}..${commit:0:12} failed"
files="$(sort -u <<< "$files")"
outside=()
while IFS= read -r f; do
  [ -n "$f" ] || continue
  case "$f" in
    rootfs/*|images/*) outside+=("$f") ;;                                            # the image build contexts
    charts/ingress-nginx/*|distribution/chart/*|distribution/chart-multiplier) ;;   # the chart
    *.md|docs/*|changelog/*|.github/*) ;;                                            # docs, CI
    test/*|*_test.go) ;;                                                             # tests
    distribution/release/*|distribution/smoke/*|distribution/refresh/*|distribution/registry/*) ;;
    distribution/mirror/*|distribution/vex/*|distribution/ci/*|distribution/e2e/*|distribution/perf/*) ;;
    distribution/*-tests/*|distribution/lint.sh|distribution/check-updates.sh|distribution/REVISION_FLOOR) ;;
    distribution/.gitignore) ;;
    *) outside+=("$f") ;;
  esac
done <<< "$files"
if [ "${#outside[@]}" -gt 0 ]; then
  printf '  %s\n' "${outside[@]}" >&2
  die "${#outside[@]} file(s) since ${base:0:12} reach the images: a build, or a chart-only release from a release branch at ${base:0:12} with only the chart change"
fi
echo "the commits since ${base:0:12} change only the chart and files outside the images"
exit
}
