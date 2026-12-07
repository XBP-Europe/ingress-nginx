#!/usr/bin/env bash
# git in this clone as the release's GitHub App (plan §8 Tokens): the App's bot as the tagger of the tags the
# release pushes (xbp-rev/<N>, the release tag), and its installation token for pushes to github.com, both in
# this clone's config only. The tag rulesets let only the App create those tags.
#
#   GH_TOKEN=<installation token> distribution/ci/app-git.sh APP_SLUG
set -euo pipefail
if [ $# != 1 ] || [ -z "${GH_TOKEN:-}" ]; then echo "usage: GH_TOKEN=… app-git.sh APP_SLUG" >&2; exit 2; fi
bot="$1[bot]"
id="$(gh api "users/$bot" --jq .id)"
git config --local user.name "$bot"
git config --local user.email "$id+$bot@users.noreply.github.com"
header="$(printf 'x-access-token:%s' "$GH_TOKEN" | base64 -w0)"
echo "::add-mask::$header"
git config --local "http.https://github.com/.extraheader" "AUTHORIZATION: basic $header"
echo "git as $bot <$id+$bot@users.noreply.github.com>"
