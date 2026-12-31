#!/usr/bin/env bash
# The chart gate's install (plan §7 step 4): the release chart, pulled from staging by digest, installed in a
# throwaway kind cluster that can only get its ghcr.io images from a local registry holding the release
# record's digests under the public paths, with a short smoke test. Until the publication those digests exist
# in staging only, so the chart's public references cannot be pulled from ghcr.io yet; the cluster gets them
# from the local registry, as the only host for ghcr.io (no fallback), and ghcr.io resolves to nothing on
# the nodes, so a pull of anything else fails instead of passing.
#
#   chart-gate.sh RECORD CHART_REF PUBLIC
#     RECORD     the release record (revision.sh record), with the staged repositories of the controller and
#                certgen (staged_in; a reused certgen: the public one)
#     CHART_REF  the staged chart by digest (<repository>@sha256:…), as chart.sh push printed it
#     PUBLIC     the public path the chart pins its images under (ghcr.io/xbp-europe/ingress-nginx)
#
# Checks: helm install --wait (the controller ready, the admission webhook's certgen jobs done); the webhook
# accepts a valid Ingress and refuses one with a blocklisted annotation word; the controller answers a request;
# every ghcr.io image the pods run and the nodes pulled is a digest of the record, the controller and certgen
# among them. KEEP=1 keeps the cluster. Needs docker, kind, kubectl, helm (smoke/fetch-tools.sh), crane
# (registry/fetch-tools.sh), jq, curl. REGISTRY_PLAIN_HTTP=1: the staged repositories are a local test
# registry. Exit 0 passed, 1 failed, 2 usage.
{  # parsed as a whole before it runs: bash reads a script while executing it, and editing a running
   # script made it execute shifted code
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
die() { echo "ERROR: $*" >&2; exit 1; }
step() { printf '\n==> %s\n' "$*"; }
[ $# = 3 ] || { sed -n '2,/^{  # parsed/p' "$0" | sed '$d; s/^# \{0,1\}//' >&2; exit 2; }
RECORD="$1"; CHART_REF="$2"; PUBLIC="$3"
[[ "$CHART_REF" =~ ^[^@]+@sha256:[0-9a-f]{64}$ ]] || die "CHART_REF must be <repository>@sha256:<64 hex>"
KIND="${KIND:-kind}"
for t in docker "$KIND" kubectl helm crane jq curl; do command -v "$t" >/dev/null || die "missing tool: $t"; done
CRANE=()
if [ "${REGISTRY_PLAIN_HTTP:-0}" = 1 ]; then CRANE=(--insecure); fi
REGISTRY_IMAGE=registry:3.1.5@sha256:4462e9291b968e7103f505f94c7613450e6939a5e74809470b3984353f116e8e
NODE_IMAGE="$(sed -n 's/^NODE_IMAGE="${NODE_IMAGE:-\(kindest\/node:[^}]*\)}"$/\1/p' "$HERE/../smoke/kind-smoke.sh")"
[[ "$NODE_IMAGE" =~ ^kindest/node:v[0-9.]+@sha256:[0-9a-f]{64}$ ]] || die "cannot read the pinned kind node image from smoke/kind-smoke.sh"
CLUSTER="xbp-chart-gate-$$"; MIRROR="xbp-chart-gate-registry-$$"
W="$(mktemp -d)"; KCFG="$W/kubeconfig"
# shellcheck disable=SC2317  # called by the trap
cleanup() {
  [ "${KEEP:-0}" = 1 ] && { echo "kept: kind cluster $CLUSTER (kubeconfig $KCFG), registry $MIRROR"; return; }
  "$KIND" delete cluster --name "$CLUSTER" >/dev/null 2>&1 || true
  docker rm -f "$MIRROR" >/dev/null 2>&1 || true
  rm -rf "$W"
}
trap cleanup EXIT
k() { kubectl --kubeconfig "$KCFG" "$@"; }
# Stops a port-forward started as `k … port-forward … & PF=$!`: $! is the subshell that runs the function k, and
# killing only that leaves kubectl running with the port, so the next port-forward fails ("address already in
# use") and requests keep reaching the pod the old one forwards to (startup-scale's first CI run, 2026-12-31).
pf_stop() { [ -n "${1:-}" ] || return 0; pkill -P "$1" 2>/dev/null || true; kill "$1" 2>/dev/null || true; wait "$1" 2>/dev/null || true; }

# what the record allows: the controller's and certgen's index and platform digests
mapfile -t ALLOWED < <(jq -r '[.index_digest, .platform_digests[], .certgen.index_digest, .certgen.platform_digests[]] | .[]' "$RECORD" | sort -u)
[ "${#ALLOWED[@]}" -ge 4 ] || die "$RECORD has too few digests"
CTRL_IDX="$(jq -r .index_digest "$RECORD")"; CG_IDX="$(jq -r .certgen.index_digest "$RECORD")"
PUB_PATH="${PUBLIC#*/}"   # xbp-europe/ingress-nginx

step "the local registry: the record's digests under the public paths"
docker run -d --name "$MIRROR" -p 127.0.0.1::5000 "$REGISTRY_IMAGE" >/dev/null
PORT="$(docker port "$MIRROR" 5000/tcp | head -1 | sed 's/.*://')"; M="localhost:$PORT"
for _ in $(seq 1 30); do curl -fsS "http://$M/v2/" >/dev/null 2>&1 && break; sleep 1; done
copy() { # SRC_REPO DIGEST NAME: SRC_REPO@DIGEST (index and platforms) to the mirror's PUB_PATH/NAME
  crane "${CRANE[@]}" copy "$1@$2" "$M/$PUB_PATH/$3@$2" >/dev/null 2>&1 || die "cannot copy $1@$2"
  [ "$(crane --insecure digest "$M/$PUB_PATH/$3@$2")" = "$2" ] || die "the copy of $1@$2 has another digest"
  echo "$PUBLIC/$3@$2 <- $1"
}
copy "$(jq -r .staged_in "$RECORD")" "$CTRL_IDX" controller
copy "$(jq -r .certgen.staged_in "$RECORD")" "$CG_IDX" kube-webhook-certgen

step "the chart, pulled by digest"
# the chart's layer by its media type (helm's layer has no file name, so oras pull would skip it)
layer="$(crane "${CRANE[@]}" manifest "$CHART_REF" |
  jq -r '[.layers[] | select(.mediaType == "application/vnd.cncf.helm.chart.content.v1.tar+gzip") | .digest] | if length == 1 then .[0] else empty end')"
[[ "$layer" =~ ^sha256:[0-9a-f]{64}$ ]] || die "$CHART_REF is not one helm chart"
TGZ="$W/chart.tgz"
crane "${CRANE[@]}" blob "${CHART_REF%@*}@$layer" > "$TGZ" || die "cannot fetch the chart of $CHART_REF"
[ "sha256:$(sha256sum "$TGZ" | cut -d' ' -f1)" = "$layer" ] || die "the chart package does not match its digest"
echo "$(tar -xzOf "$TGZ" --wildcards '*/Chart.yaml' | sed -n 's/^version: //p' | head -1) from $CHART_REF"

step "kind cluster $CLUSTER: ghcr.io only from $MIRROR"
cat > "$W/kind.yaml" <<EOF
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
containerdConfigPatches:
- |-
  [plugins."io.containerd.grpc.v1.cri".registry]
    config_path = "/etc/containerd/certs.d"
nodes:
- role: control-plane
  kubeadmConfigPatches:
  - |
    kind: KubeletConfiguration
    localStorageCapacityIsolation: false
EOF
"$KIND" create cluster --name "$CLUSTER" --kubeconfig "$KCFG" --config "$W/kind.yaml" --image "$NODE_IMAGE" --wait 120s >/dev/null ||
  die "kind cluster failed"
docker network connect kind "$MIRROR"
for node in $("$KIND" get nodes --name "$CLUSTER"); do
  docker exec -i "$node" sh -c "mkdir -p /etc/containerd/certs.d/ghcr.io && cat > /etc/containerd/certs.d/ghcr.io/hosts.toml" <<EOF
server = "http://$MIRROR:5000"

[host."http://$MIRROR:5000"]
  capabilities = ["pull", "resolve"]
EOF
  docker exec "$node" grep -qx "server = \"http://$MIRROR:5000\"" /etc/containerd/certs.d/ghcr.io/hosts.toml ||
    die "$node: the ghcr.io mirror configuration was not written"
  docker exec "$node" sh -c 'echo "0.0.0.0 ghcr.io" >> /etc/hosts'
  [ "$(docker exec "$node" getent hosts ghcr.io | awk '{print $1}')" = 0.0.0.0 ] || die "$node still resolves ghcr.io"
done
echo "nodes: ghcr.io -> $MIRROR, ghcr.io resolves to 0.0.0.0"

step "helm install from the chart package"
helm install xbp "$TGZ" --kubeconfig "$KCFG" -n ingress-nginx --create-namespace --wait --timeout 10m \
  --set controller.service.type=NodePort > "$W/install.log" 2>&1 || {
  cat "$W/install.log" >&2; k get pods -A >&2 || true; k get events -n ingress-nginx --sort-by=.lastTimestamp | tail -20 >&2 || true
  die "helm install failed"; }
echo "installed: $(k -n ingress-nginx get deploy -o jsonpath='{range .items[*]}{.metadata.name} {.status.readyReplicas}/{.spec.replicas}{"\n"}{end}')"

step "smoke"
k create namespace demo >/dev/null
ing() { # NAME [REWRITE_TARGET]: an Ingress without endpoints, with the annotation only when given
  cat <<EOF
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: $1
  namespace: demo
  annotations: {${2:+nginx.ingress.kubernetes.io/rewrite-target: "$2"}}
spec:
  ingressClassName: nginx
  rules:
  - host: gate.example
    http: {paths: [{path: /$1, pathType: Prefix, backend: {service: {name: none, port: {number: 80}}}}]}
EOF
}
for _ in $(seq 1 30); do ing valid | k apply -f - >/dev/null 2>"$W/valid.err" && break; sleep 2; done
k -n demo get ingress valid >/dev/null 2>&1 || { cat "$W/valid.err" >&2; die "the admission webhook refused a valid Ingress"; }
echo "the admission webhook accepts a valid Ingress"
# the overlay's annotation-value-word-blocklist (serviceaccount among its words), in any annotation's value
if ing blocked /serviceaccount | k apply -f - >/dev/null 2>"$W/blocked.err"; then
  die "the admission webhook accepted a blocklisted annotation word (serviceaccount)"
fi
grep -q 'denied the request' "$W/blocked.err" || { cat "$W/blocked.err" >&2; die "refused, but not by the admission webhook"; }
echo "the admission webhook refuses a blocklisted annotation word: $(sed -n 's/.*denied the request: //p' "$W/blocked.err" | head -1 | cut -c1-120)"
k -n ingress-nginx port-forward svc/xbp-ingress-nginx-controller 18080:80 > "$W/pf.log" 2>&1 & PF=$!
code=""
for _ in $(seq 1 30); do code="$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: gate.example' http://127.0.0.1:18080/valid || true)"; [ "$code" = 503 ] && break; sleep 1; done
pf_stop "$PF"
[ "$code" = 503 ] || die "the controller answered $code for an Ingress without endpoints, not 503"
echo "the controller routes: 503 for the Ingress without endpoints"

step "every ghcr.io image is a digest of the record"
mapfile -t ran < <(k get pods -A -o json | jq -r '.items[].status | (.containerStatuses // []) + (.initContainerStatuses // []) | .[].imageID' |
  grep 'ghcr.io/' | sort -u)
pulled=()
for node in $("$KIND" get nodes --name "$CLUSTER"); do
  mapfile -t -O "${#pulled[@]}" pulled < <(docker exec "$node" crictl images -o json | jq -r '.images[].repoDigests[]?' | grep '^ghcr.io/' || true)
done
bad=0; seen_ctrl=0; seen_cg=0
for ref in "${ran[@]}" "${pulled[@]}"; do
  d="${ref##*@}"
  if grep -qx "$d" < <(printf '%s\n' "${ALLOWED[@]}"); then
    case "$ref" in "$PUBLIC/controller@"*) seen_ctrl=1 ;; "$PUBLIC/kube-webhook-certgen@"*) seen_cg=1 ;; esac
  else
    echo "not in the record: $ref" >&2; bad=1
  fi
done
[ "$bad" = 0 ] || die "an image that is not the record's ran"
if [ "$seen_ctrl" != 1 ] || [ "$seen_cg" != 1 ]; then
  die "the controller ($seen_ctrl) or certgen ($seen_cg) was not pulled from the record"
fi
printf '%s\n' "${ran[@]}" "${pulled[@]}" | sort -u | sed 's/^/  /'
echo "CHART GATE PASSED: $(basename "$TGZ")"
exit
}
