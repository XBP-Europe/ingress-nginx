#!/usr/bin/env bash
# Tests of the overlay's alert rules (distribution/chart/values.yaml, controller.metrics.prometheusRule.rules)
# with promtool: the rules load (promtool check rules), and the cases of distribution/chart/rules-test.yaml
# (synthetic series, promtool test rules) give the alerts they expect.
#
#   distribution/chart/test-rules.sh
#
# Needs docker (yq as in distribution/lint.sh, promtool from the Prometheus image below). Exit 0 when the rules
# load and every case passes.
{  # parsed as a whole before it runs: bash reads a script while executing it, and editing a running
   # script made it execute shifted code
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
YQ="$(sed -n 's/^YQ=//p' "$HERE/../lint.sh")"   # digest-pinned mikefarah/yq, as in lint.sh
PROMETHEUS_IMAGE=prom/prometheus:v3.17.0@sha256:a6f2ddb4d32d78318cb4b13444db5bc15121785be19b74599ae1067a9a20761c
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
docker run --rm -v "$HERE:/in:ro" "$YQ" eval \
  '{"groups": [{"name": "ingress-nginx", "rules": .controller.metrics.prometheusRule.rules}]}' /in/values.yaml > "$T/rules.yaml"
cp "$HERE/rules-test.yaml" "$T/"
chmod -R a+rX "$T"   # the image runs as nobody
echo "$(grep -c -- '- alert:' "$T/rules.yaml") rules from distribution/chart/values.yaml"
docker run --rm --entrypoint promtool -v "$T:/t:ro" -w /t "$PROMETHEUS_IMAGE" check rules rules.yaml
docker run --rm --entrypoint promtool -v "$T:/t:ro" -w /t "$PROMETHEUS_IMAGE" test rules rules-test.yaml
exit
}
