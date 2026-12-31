#!/usr/bin/env bash
# A Helm upgrade from release N-1 to N in a throwaway kind cluster under traffic, as every release reaches
# users: a rolling replacement of the controller pods (NGF's NFR "upgrade", KIC's upgrade_test.go). Two
# controller replicas of the published chart N-1 serve three kinds of traffic through the controller Service
# while `helm upgrade` installs N; every request must succeed:
#   - HTTP/1.1 (fortio, keep-alive connections) and HTTP/2 over TLS (fortio -h2) to a backend: only 200s, no
#     socket error;
#   - WebSocket: a new connection every 200 ms, the upgrade (101) and one text frame echoed (upgrade/ws.py
#     in the cluster; a connection open while its controller pod drains may end, a new one may not fail).
#
#   distribution/smoke/upgrade-under-traffic.sh FROM_VERSION TO_IMAGE
#     FROM_VERSION  the chart version of release N-1 in oci://ghcr.io/xbp-europe/charts/ingress-nginx
#                   (its images by digest, pulled by the kind node), or in FROM_CHART
#     TO_IMAGE      the controller image of N (local, loaded into kind); its chart: build-chart.sh of COMMIT
#   FROM_CHART=REF  where FROM_VERSION comes from: an OCI chart reference, or the URL of a Helm repository
#                   (its chart ingress-nginx). FROM_CHART=https://kubernetes.github.io/ingress-nginx with
#                   FROM_VERSION 4.15.1 upgrades from the last chart of kubernetes/ingress-nginx, the way most
#                   installations come to this distribution               [oci://ghcr.io/xbp-europe/charts/ingress-nginx]
#   FROM_VALUES=FILE  a values file for the install of N-1, e.g. upgrade/upstream-prepared.yaml (the upstream
#                   chart with our preStop pause, as distribution/chart/README.md says to switch)
#   COMMIT=REV      the chart of N from that commit                                              [HEAD]
#   CERTGEN=IMAGE   N's kube-webhook-certgen (loaded into kind)                [the image N's chart pins]
#   SECONDS_BEFORE=20 SECONDS_AFTER=20   traffic before the upgrade and after its rollout
#   UPGRADE_BUDGET=240                   the longest the upgrade (rollout, N-1 pods gone) may take
#   UPGRADE_SET='--set …'                more helm upgrade arguments, e.g. the negative control
#                                        '--set controller.updateStrategy.type=Recreate' (downtime: must fail)
#   KEEP=1          keep the cluster afterwards
#
# Needs docker, kind, kubectl and helm (smoke/bin, from fetch-tools.sh), python3. Uses its own kubeconfig;
# the current kubectl context is never touched. The WebSocket pods run TO_IMAGE as root with Alpine's python3
# added (apk), only in this cluster. Exit 0 when every request succeeded, 1 otherwise or on a setup error.
# Results: distribution/smoke/work/upgrade-<time>/ (fortio JSON, WebSocket JSON, summary.txt).
{  # parsed as a whole before it runs: bash reads a script while executing it, and editing a running
   # script made it execute shifted code
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(git -C "$HERE" rev-parse --show-toplevel)"
[ $# = 2 ] || { sed -n '2,/^# Results/p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
FROM_VERSION="$1"; TO_IMAGE="$2"
CHART_REPO=oci://ghcr.io/xbp-europe/charts/ingress-nginx
FROM_CHART="${FROM_CHART:-$CHART_REPO}"
case "$FROM_CHART" in
  https://*) from_ref=(ingress-nginx --repo "$FROM_CHART") ;;   # a Helm repository
  *)         from_ref=("$FROM_CHART") ;;                        # an OCI reference
esac
BIN="$HERE/bin"; export PATH="$BIN:$PATH"
for t in kind kubectl helm docker python3; do command -v "$t" >/dev/null || { echo "missing $t (distribution/smoke/fetch-tools.sh)" >&2; exit 1; }; done
FORTIO_PIN="$(sed -n 's/^FORTIO_PIN=//p' "$REPO/distribution/perf/run-perf.sh")"; FORTIO="${FORTIO_PIN%@*}"
BACKEND_IMAGE="$(sed -n 's/^BACKEND_IMAGE=//p' "$HERE/kind-smoke.sh")"
NODE_IMAGE="${NODE_IMAGE:-$(sed -n 's/^NODE_IMAGE="\${NODE_IMAGE:-\(.*\)}"$/\1/p' "$HERE/kind-smoke.sh")}"
BEFORE="${SECONDS_BEFORE:-20}"; AFTER="${SECONDS_AFTER:-20}"
CLUSTER="xbp-upgrade-$$"
OUT="$HERE/work/upgrade-$(date +%Y%m%dT%H%M%S)"; mkdir -p "$OUT"
KCFG="$OUT/kubeconfig"; export HELM_CACHE_HOME="$OUT/helm/cache" HELM_CONFIG_HOME="$OUT/helm/config" \
  HELM_DATA_HOME="$OUT/helm/data" HELM_REGISTRY_CONFIG="$OUT/helm/registry.json"
k() { kubectl --kubeconfig "$KCFG" "$@"; }
step() { printf '\n==> %s\n' "$*"; }
cleanup() { [ "${KEEP:-0}" = 1 ] || kind delete cluster --name "$CLUSTER" --kubeconfig "$KCFG" >/dev/null 2>&1 || true; }
trap cleanup EXIT

step "kind cluster $CLUSTER"
printf 'kind: Cluster\napiVersion: kind.x-k8s.io/v1alpha4\nnodes:\n- role: control-plane\n  kubeadmConfigPatches:\n  - |\n    kind: KubeletConfiguration\n    localStorageCapacityIsolation: false\n' > "$OUT/kind.yaml"
kind create cluster --name "$CLUSTER" --kubeconfig "$KCFG" --config "$OUT/kind.yaml" --image "$NODE_IMAGE" --wait 120s >/dev/null
for i in "$BACKEND_IMAGE" "$FORTIO_PIN"; do docker image inspect "$i" >/dev/null 2>&1 || docker pull -q "$i" >/dev/null; done
docker tag "$FORTIO_PIN" "$FORTIO"
for i in "$BACKEND_IMAGE" "$FORTIO" "$TO_IMAGE" ${CERTGEN:+"$CERTGEN"}; do "$HERE/kind-load.sh" kind "$CLUSTER" "$i" >/dev/null; done

step "release N-1: chart $FROM_VERSION from $FROM_CHART, two replicas"
common=(--set controller.replicaCount=2 --set controller.service.type=ClusterIP
        --set controller.admissionWebhooks.enabled=true --wait --timeout 300s)
helm --kubeconfig "$KCFG" install ingress-nginx "${from_ref[@]}" --version "$FROM_VERSION" -n ingress-nginx --create-namespace \
  ${FROM_VALUES:+-f "$FROM_VALUES"} "${common[@]}" >/dev/null
from_image="$(k -n ingress-nginx get deploy ingress-nginx-controller -o jsonpath='{.spec.template.spec.containers[0].image}')"
echo "N-1 controller: $from_image"

step "backends, Ingresses, clients"
k create namespace demo >/dev/null
ws_py="$(cat "$HERE/upgrade/ws.py")"
k -n demo create configmap ws-py --from-literal=ws.py="$ws_py" >/dev/null
k apply -f - >/dev/null <<EOF
apiVersion: apps/v1
kind: Deployment
metadata: {name: app, namespace: demo}
spec:
  replicas: 2
  selector: {matchLabels: {app: app}}
  template:
    metadata: {labels: {app: app}}
    spec:
      containers: [{name: nginx, image: "$BACKEND_IMAGE", imagePullPolicy: Never, ports: [{containerPort: 80}]}]
---
apiVersion: v1
kind: Service
metadata: {name: app, namespace: demo}
spec: {selector: {app: app}, ports: [{port: 80, targetPort: 80}]}
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: ws, namespace: demo}
spec:
  replicas: 1
  selector: {matchLabels: {app: ws}}
  template:
    metadata: {labels: {app: ws}}
    spec:
      securityContext: {runAsUser: 0}
      containers:
      - name: ws
        image: "$TO_IMAGE"
        imagePullPolicy: Never
        command: [sh, -c, "apk add --no-cache -q python3 && exec python3 -I /ws/ws.py server 8080"]
        ports: [{containerPort: 8080}]
        readinessProbe: {tcpSocket: {port: 8080}, periodSeconds: 2}
        volumeMounts: [{name: ws, mountPath: /ws}]
      volumes: [{name: ws, configMap: {name: ws-py}}]
---
apiVersion: v1
kind: Service
metadata: {name: ws, namespace: demo}
spec: {selector: {app: ws}, ports: [{port: 8080, targetPort: 8080}]}
---
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata: {name: app, namespace: demo}
spec:
  ingressClassName: nginx
  rules:
  - host: app.example
    http: {paths: [{path: /, pathType: Prefix, backend: {service: {name: app, port: {number: 80}}}}]}
  - host: ws.example
    http: {paths: [{path: /, pathType: Prefix, backend: {service: {name: ws, port: {number: 8080}}}}]}
EOF
k -n demo rollout status deploy/app --timeout=120s >/dev/null
k -n demo rollout status deploy/ws --timeout=180s >/dev/null
svc="ingress-nginx-controller.ingress-nginx.svc.cluster.local"
ready=0
probe() { # HOST: fortio's own curl through the controller Service, in a pod of its own; its log in $OUT/probe-HOST.txt
  # (not `kubectl run -i`: what a quick command writes before kubectl attaches is lost, in CI the status line)
  local pod="probe-$RANDOM" phase=""
  k -n demo run "$pod" --restart=Never --image="$FORTIO" --image-pull-policy=Never -- \
    curl -H "Host: $1" "http://$svc/" >/dev/null 2>&1 || return 1
  for _ in $(seq 1 60); do
    phase="$(k -n demo get pod "$pod" -o jsonpath='{.status.phase}' 2>/dev/null)"
    case "$phase" in Succeeded|Failed) break ;; esac
    sleep 1
  done
  k -n demo logs "pod/$pod" > "$OUT/probe-$1.txt" 2>&1 || true
  k -n demo delete pod "$pod" --wait=false >/dev/null 2>&1 || true
  grep -q ' 200 OK' "$OUT/probe-$1.txt"
}
for _ in $(seq 1 30); do  # both Ingress hosts answer through the controller Service
  if probe app.example && probe ws.example; then ready=1; break; fi
  sleep 2
done
if [ "$ready" != 1 ]; then
  echo "the Ingresses do not answer through N-1; the last probes:" >&2
  tail -n 5 "$OUT"/probe-*.txt >&2 || true
  k get pods,ingress -A -o wide >&2 || true
  k -n ingress-nginx logs deploy/ingress-nginx-controller --tail=30 >&2 || true
  k -n demo logs deploy/ws --tail=20 >&2 || true
  exit 1
fi

budget="${UPGRADE_BUDGET:-240}"; total=$((BEFORE + budget + AFTER))
step "traffic for $total s: $BEFORE s, the upgrade (at most $budget s), at least $AFTER s after it"
for kind_ in h1 h2; do
  if [ "$kind_" = h1 ]; then url="http://$svc/"; extra=(); else url="https://$svc/"; extra=(-h2 -k); fi
  k -n demo run "fortio-$kind_" --restart=Never --image="$FORTIO" --image-pull-policy=Never -- \
    load -quiet -c 4 -qps 40 -t "${total}s" "${extra[@]}" -H "Host: app.example" "$url" >/dev/null
done
k -n demo run ws-client --restart=Never --image="$TO_IMAGE" --image-pull-policy=Never \
  --overrides='{"spec":{"securityContext":{"runAsUser":0},"volumes":[{"name":"ws","configMap":{"name":"ws-py"}}],"containers":[{"name":"ws-client","image":"'"$TO_IMAGE"'","imagePullPolicy":"Never","command":["sh","-c","apk add --no-cache -q python3 && exec python3 -I /ws/ws.py client '"$svc"' 80 ws.example '"$total"' 0.2"],"volumeMounts":[{"name":"ws","mountPath":"/ws"}]}]}}' >/dev/null
for p in fortio-h1 fortio-h2 ws-client; do k -n demo wait --for=condition=Ready "pod/$p" --timeout=180s >/dev/null; done
t0=$(date +%s)
sleep "$BEFORE"

step "helm upgrade to N: $TO_IMAGE"
CHART_DIR="$OUT/chart"; "$REPO/distribution/chart/build-chart.sh" --out "$CHART_DIR" --commit "${COMMIT:-HEAD}" >/dev/null
reg="${TO_IMAGE%%/*}"; rest="${TO_IMAGE#*/}"; repo="${rest%:*}"; tag="${TO_IMAGE##*:}"
cg=()
if [ -n "${CERTGEN:-}" ]; then c_rest="${CERTGEN#*/}"
  cg=(--set "controller.admissionWebhooks.patch.image.registry=${CERTGEN%%/*}" --set "controller.admissionWebhooks.patch.image.image=${c_rest%:*}"
      --set "controller.admissionWebhooks.patch.image.tag=${CERTGEN##*:}" --set controller.admissionWebhooks.patch.image.digest=); fi
helm --kubeconfig "$KCFG" upgrade ingress-nginx "$CHART_DIR/ingress-nginx" -n ingress-nginx "${common[@]}" "${cg[@]}" \
  --set controller.image.registry="$reg" --set controller.image.image="$repo" --set controller.image.tag="$tag" \
  --set controller.image.digest="" --set controller.image.pullPolicy=Never --set controller.image.chroot=false \
  ${UPGRADE_SET:-} >/dev/null
k -n ingress-nginx rollout status deploy/ingress-nginx-controller --timeout="${budget}s" >/dev/null
left=1
for _ in $(seq 1 "$budget"); do  # the N-1 pods have drained and are gone
  left="$(k -n ingress-nginx get pods -l app.kubernetes.io/component=controller -o json | python3 -c '
import json, sys; print(sum(1 for p in json.load(sys.stdin)["items"] if p["spec"]["containers"][0]["image"] == sys.argv[1]))' "$from_image")"
  [ "$left" = 0 ] && break; sleep 1
done
done_at=$(( $(date +%s) - t0 ))
echo "N running, N-1 pods gone ($left left) $done_at s into the traffic"

step "results"
fail=0
[ "$left" = 0 ] || { echo "FAIL: $left pods of N-1 still there"; fail=1; }
[ "$done_at" -le $((BEFORE + budget)) ] || { echo "FAIL: the upgrade took longer than its $budget s window"; fail=1; }
for p in fortio-h1 fortio-h2 ws-client; do
  k -n demo wait --for=jsonpath='{.status.phase}'=Succeeded "pod/$p" --timeout="$((total + 120))s" >/dev/null 2>&1 ||
    { echo "FAIL: $p did not end successfully"; fail=1; }
  k -n demo logs "$p" > "$OUT/$p.log" 2>&1 || true
done
python3 -I - "$OUT" > "$OUT/summary.txt" <<'RESULTS' || fail=1
import json, os, re, sys
out = sys.argv[1]; bad = 0
for kind in ("h1", "h2"):
    # fortio's text summary: "Code 200 : 11200 (100.0 %)" per status (-1: a socket error), "All done N calls"
    text = open(os.path.join(out, f"fortio-{kind}.log")).read()
    codes = {c: int(n) for c, n in re.findall(r"^Code (-?\d+) : (\d+)", text, re.M)}
    done = re.search(r"^All done (\d+) calls", text, re.M)
    n = int(done.group(1)) if done else 0
    ok = n > 0 and set(codes) == {"200"} and codes["200"] == n
    bad |= not ok
    print(f"{'ok  ' if ok else 'FAIL'} {kind}: {n} requests, status codes {codes}")
text = open(os.path.join(out, "ws-client.log")).read().strip().splitlines()
try:
    w = json.loads(text[-1])
except (IndexError, ValueError):
    print("FAIL websocket: no client result"); sys.exit(1)
ok = w["attempts"] > 0 and w["failures"] == 0
bad |= not ok
print(f"{'ok  ' if ok else 'FAIL'} websocket: {w['attempts']} connections, {w['failures']} failed")
for e in w["errors"]:
    print("     " + e)
sys.exit(1 if bad else 0)
RESULTS
cat "$OUT/summary.txt"
echo "from $from_image (chart $FROM_VERSION, $FROM_CHART) to $TO_IMAGE: $([ "$fail" = 0 ] && echo PASS || echo FAIL)" | tee -a "$OUT/summary.txt"
exit "$fail"
}
