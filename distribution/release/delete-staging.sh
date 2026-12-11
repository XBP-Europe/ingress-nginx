#!/usr/bin/env bash
# The staging packages, deleted once a release is published (release.yml, job staging-cleanup). Staging holds a
# release's images and chart only until publish.sh has copied them to the public packages, and a staged build
# is signed like a release (VERIFY.md "Staging"), so it is not left there. Only when no reservation is still
# unpublished: the recovery of a reserved N publishes it from its staged digests (release.yml, job recover).
# The next release creates the packages again.
#
#   distribution/release/delete-staging.sh REMOTE STAGING    REMOTE: a git remote or URL (the xbp-rev/* tags)
#                                                            STAGING: ghcr.io/<org>/<path>/staging
#   DRY_RUN=1 distribution/release/delete-staging.sh ...     only say what it would delete
#
# GH_TOKEN: admin on the packages (a workflow's token has it on the packages that workflow created). Exit 0 when
# the packages are gone, or kept for an unpublished reservation; 1 when a deletion failed; 2 usage.
{  # parsed as a whole before it runs (see revision.sh)
set -euo pipefail
die() { echo "ERROR: $*" >&2; exit 1; }
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[ $# = 2 ] || { sed -n '2,/^# GH_TOKEN/p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
remote="$1"; staging="$2"
[[ "$staging" =~ ^ghcr\.io/([a-z0-9-]+)/(.+)$ ]] || { echo "not ghcr.io/<org>/<path>: $staging" >&2; exit 2; }
org="${BASH_REMATCH[1]}"; path="${BASH_REMATCH[2]}"
[ "${DRY_RUN:-0}" = 1 ] || [ -n "${GH_TOKEN:-}" ] || die "GH_TOKEN is not set"

tags="$(git ls-remote --tags --refs "$remote" 'refs/tags/xbp-rev/*')" || die "cannot list the xbp-rev/* tags of $remote"
pending=()
for n in $(sed -n 's#.*refs/tags/xbp-rev/\([0-9][0-9]*\)$#\1#p' <<<"$tags" | sort -n); do
  st="$("$HERE/revision.sh" state "$remote" "$n")" || die "cannot read the state of release $n"
  [ "$st" != reserved ] || pending+=("$n")
done
if [ "${#pending[@]}" -gt 0 ]; then
  echo "staging kept: release ${pending[*]} reserved, not published (a recovery publishes from staging)"
  exit 0
fi

rc=0
for p in controller nginx kube-webhook-certgen charts/ingress-nginx; do
  name="$path/$p"
  if [ "${DRY_RUN:-0}" = 1 ]; then echo "would delete ghcr.io/$org/$name"; continue; fi
  if err="$(gh api -X DELETE "/orgs/$org/packages/container/${name//\//%2F}" 2>&1 >/dev/null)"; then
    echo "deleted ghcr.io/$org/$name"
  elif grep -q 'HTTP 404' <<<"$err"; then
    echo "not there: ghcr.io/$org/$name"
  else
    echo "ERROR: cannot delete ghcr.io/$org/$name: $(head -c 300 <<<"$err")" >&2; rc=1
  fi
done
exit "$rc"
}
