#!/usr/bin/env bash
# Start-up at scale (as NIC's test_batch_startup_times.py and NGF's reconfig test): how one controller copes with
# many Ingresses. It sizes per-Ingress config safety (each of its rounds tests the whole configuration) and shows
# what a rolling restart costs at production-like sizes and above.
#
#   distribution/perf/startup-scale.sh IMAGE
#   SIZES="300 1000"  Ingress counts, one after the other in the same cluster                     [300 1000]
#   TLS_EVERY=3       every 3rd Ingress with its own TLS Secret (the secret sync is what makes start-up slow)
#   CRS_EVERY=50      every 50th with ModSecurity and the CRS (enable-owasp-core-rules), the rest plain
#   RESTARTS=2        controller restarts per size
#   LIVE_WAIT=1800    the longest wait for the last Ingress to answer, in seconds
#   KEEP=1            keep the cluster afterwards
#
# Per size, in one kind cluster with the chart (this repository's overlay, admission webhook on, as deployed):
#   apply    all Ingresses of the size in one kubectl apply, after the previous size's are gone: how long the
#            apply takes (each Ingress passes the admission webhook), until the last Ingress answers, and the
#            reloads meanwhile
#   restart  RESTARTS times: delete the controller pod; until the new pod is Ready, until the last Ingress
#            answers through it, its reloads in its first 120 s, and its memory (cgroup) then
# Results: distribution/perf/work/startup-<time>/ (results.json, summary.md). Numbers compare builds on one
# machine; they are not capacity figures. Uses its own kubeconfig; the current kubectl context is never touched.
{  # parsed as a whole before it runs: bash reads a script while executing it, and editing a running
   # script made it execute shifted code
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
REPO="$(git -C "$HERE" rev-parse --show-toplevel)"
KIND="${KIND:-$ROOT/smoke/bin/kind}"
CLUSTER=ingress-scale
KCFG="$HERE/work/kubeconfig-scale"   # under work/, which git ignores
INPUTS="${INPUTS:-$ROOT/smoke/inputs}"
BACKEND_IMAGE=nginx:1.30-alpine
SIZES="${SIZES:-300 1000}"; TLS_EVERY="${TLS_EVERY:-3}"; CRS_EVERY="${CRS_EVERY:-50}"; RESTARTS="${RESTARTS:-2}"; LIVE_WAIT="${LIVE_WAIT:-1800}"
PF=18643; PFPID=""
[ $# = 1 ] || { sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
IMAGE="$1"
[ -x "$KIND" ] || { echo "kind not found at $KIND" >&2; exit 1; }
OUT="$HERE/work/startup-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
k() { kubectl --kubeconfig "$KCFG" "$@"; }
step() { printf '\n==> %s\n' "$*"; }
USER_CTX="$(kubectl config current-context 2>/dev/null || true)"
now() { date +%s.%N; }
since() { python3 -c "import sys; print(f'{float(sys.argv[2]) - float(sys.argv[1]):.1f}')" "$1" "$(now)"; }

built="$("$ROOT/chart/build-chart.sh" --commit "$(git -C "$REPO" rev-parse HEAD)" --out "$OUT/chart")" || { echo "chart build failed" >&2; exit 1; }
CHART="$(sed -n 's/^CHART_DIR=//p' <<<"$built")"

step "kind cluster $CLUSTER"
printf 'kind: Cluster\napiVersion: kind.x-k8s.io/v1alpha4\nnodes:\n- role: control-plane\n  kubeadmConfigPatches:\n  - |\n    kind: KubeletConfiguration\n    localStorageCapacityIsolation: false\n' > "$OUT/kind.yaml"
if ! grep -qx "$CLUSTER" < <("$KIND" get clusters 2>/dev/null); then
  "$KIND" create cluster --name "$CLUSTER" --kubeconfig "$KCFG" --config "$OUT/kind.yaml" --wait 120s >/dev/null || exit 1
fi
"$KIND" export kubeconfig --name "$CLUSTER" --kubeconfig "$KCFG" >/dev/null
docker image inspect "$BACKEND_IMAGE" >/dev/null 2>&1 || docker pull -q "$BACKEND_IMAGE" >/dev/null
for i in "$BACKEND_IMAGE" "$IMAGE"; do "$ROOT/smoke/kind-load.sh" "$KIND" "$CLUSTER" "$i" >/dev/null || { echo "cannot load $i" >&2; exit 1; }; done
echo "node: $(docker exec "$CLUSTER-control-plane" nproc) CPUs, $(docker exec "$CLUSTER-control-plane" awk '/MemTotal/ {printf "%.0f GiB", $2/1048576}' /proc/meminfo)"

step "backend and the controller $IMAGE"
k create namespace scale --dry-run=client -o yaml | k apply -f - >/dev/null
cat <<EOF | k apply -f - >/dev/null
apiVersion: v1
kind: ConfigMap
metadata: {name: backend, namespace: scale}
data: {default.conf: "server { listen 8081; location / { return 200 ok; } }\n"}
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: app, namespace: scale}
spec:
  selector: {matchLabels: {app: app}}
  template:
    metadata: {labels: {app: app}}
    spec:
      containers:
      - {name: nginx, image: $BACKEND_IMAGE, imagePullPolicy: IfNotPresent, ports: [{containerPort: 8081}],
         volumeMounts: [{name: conf, mountPath: /etc/nginx/conf.d}]}
      volumes: [{name: conf, configMap: {name: backend}}]
---
apiVersion: v1
kind: Service
metadata: {name: app, namespace: scale}
spec: {selector: {app: app}, ports: [{port: 8081, targetPort: 8081}]}
EOF
openssl req -x509 -newkey rsa:2048 -nodes -days 365 -subj "/CN=*.scale.test" -addext "subjectAltName=DNS:*.scale.test" \
  -keyout "$OUT/tls.key" -out "$OUT/tls.crt" >/dev/null 2>&1 || { echo "openssl failed" >&2; exit 1; }
reg="${IMAGE%%/*}"; rest="${IMAGE#*/}"; repo="${rest%:*}"; tag="${IMAGE##*:}"
helm --kubeconfig "$KCFG" upgrade --install ingress-nginx "$CHART" -n ingress-nginx --create-namespace \
  -f "$INPUTS/values-config.json" \
  --set controller.image.registry="$reg" --set controller.image.image="$repo" --set controller.image.tag="$tag" \
  --set controller.image.digest="" --set controller.image.pullPolicy=IfNotPresent --set controller.image.chroot=false \
  --set controller.service.type=ClusterIP --wait --timeout 300s >/dev/null || { echo "helm install failed" >&2; exit 1; }
k -n scale rollout status deploy/app --timeout=120s >/dev/null || exit 1

cpod() { # the controller pod that is not terminating
  k -n ingress-nginx get pods -l app.kubernetes.io/component=controller -o json | python3 -c '
import json, sys
for p in json.load(sys.stdin)["items"]:
    if not p["metadata"].get("deletionTimestamp"): print(p["metadata"]["name"]); break'
}
ready() { [ "$(k -n ingress-nginx get pod "$1" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; }
reloads() { k -n ingress-nginx logs "$1" -c controller --since-time="$2" 2>/dev/null | grep -c 'Backend successfully reloaded'; }
mem_mib() { k -n ingress-nginx exec "$1" -c controller -- cat /sys/fs/cgroup/memory.current 2>/dev/null | awk '{printf "%.0f", $1/1048576}'; }
# Stops the port-forward: $! of `k … &` is the subshell that runs the function k, and killing only that left
# kubectl running with the port (the first CI run: every later port-forward failed "address already in use", and
# a restart's first answers could come from the deleted pod through the old one).
pf_stop() { [ -n "${1:-}" ] || return 0; pkill -P "$1" 2>/dev/null || true; kill "$1" 2>/dev/null || true; wait "$1" 2>/dev/null || true; }
forward() { # POD: a port-forward to it (its output kept: it exits when its stream to the pod breaks)
  pf_stop "$PFPID"; k -n ingress-nginx port-forward "pod/$1" "$PF:443" >> "$OUT/port-forward.log" 2>&1 & PFPID=$!; sleep 2
}
answers() { # POD HOST: 200 through a port-forward to that pod, started again if it has exited (a port-forward
  # also dies during the long reloads of a large configuration, which looked like a controller that never updates)
  kill -0 "$PFPID" 2>/dev/null || { echo "$(date -u +%T) port-forward exited, started again" >> "$OUT/port-forward.log"; forward "$1"; }
  [ "$(curl -sk -o /dev/null --max-time 3 --resolve "$2:$PF:127.0.0.1" -w '%{http_code}' "https://$2:$PF/")" = 200 ]
}
quiet() { # POD: no reload for 20 s (at most 10 min)
  for _ in $(seq 1 30); do
    q="$(date -u +%Y-%m-%dT%H:%M:%SZ)"; sleep 20; [ "$(reloads "$1" "$q")" = 0 ] && return 0
  done; return 1
}
ingresses() { # N -> the List of N Ingresses (and their TLS Secrets) on stdout
  python3 - "$1" "$TLS_EVERY" "$CRS_EVERY" "$OUT/tls.crt" "$OUT/tls.key" <<'PY'
import base64, json, sys
n, tls_every, crs_every = map(int, sys.argv[1:4])
crt, key = (base64.b64encode(open(f, "rb").read()).decode() for f in sys.argv[4:6])
items = []
for i in range(n):
    name, host = f"s{i:04d}", f"s{i:04d}.scale.test"
    spec = {"ingressClassName": "nginx", "rules": [{"host": host, "http": {"paths": [{"path": "/", "pathType": "Prefix",
            "backend": {"service": {"name": "app", "port": {"number": 8081}}}}]}}]}
    ann = {}
    if i % tls_every == 0:
        items.append({"apiVersion": "v1", "kind": "Secret", "type": "kubernetes.io/tls",
                      "metadata": {"name": f"tls-{name}", "namespace": "scale"}, "data": {"tls.crt": crt, "tls.key": key}})
        spec["tls"] = [{"hosts": [host], "secretName": f"tls-{name}"}]
    if i % crs_every == 0:
        ann = {"nginx.ingress.kubernetes.io/enable-modsecurity": "true", "nginx.ingress.kubernetes.io/enable-owasp-core-rules": "true"}
    items.append({"apiVersion": "networking.k8s.io/v1", "kind": "Ingress",
                  "metadata": {"name": name, "namespace": "scale", "annotations": ann}, "spec": spec})
print(json.dumps({"apiVersion": "v1", "kind": "List", "items": items}))
PY
}

results="[]"
for N in $SIZES; do
  last="s$(printf '%04d' $((N - 1))).scale.test"
  step "$N Ingresses (every $TLS_EVERY. with its own TLS Secret, every $CRS_EVERY. with the CRS)"
  CPOD="$(cpod)"
  k -n scale delete ingress --all --wait=true >/dev/null 2>&1; k -n scale delete secret --field-selector type=kubernetes.io/tls >/dev/null 2>&1
  quiet "$CPOD" || echo "  the controller did not get quiet within 10 min"
  ingresses "$N" > "$OUT/ingresses-$N.json"
  t0="$(now)"; s0="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  k apply -f "$OUT/ingresses-$N.json" >/dev/null 2>"$OUT/apply-$N.err" || echo "  kubectl apply: $(tail -1 "$OUT/apply-$N.err")"
  apply_s="$(since "$t0")"
  forward "$CPOD"; live_s=""
  for _ in $(seq 1 "$LIVE_WAIT"); do answers "$CPOD" "$last" && { live_s="$(since "$t0")"; break; }; sleep 1; done
  pf_stop "$PFPID"; sleep 10
  apply_reloads="$(reloads "$CPOD" "$s0")"
  if [ -z "$live_s" ]; then   # the evidence: the controller's log since the apply, its pods and their events
    k -n ingress-nginx logs "$CPOD" -c controller --since-time="$s0" > "$OUT/stalled-$N-controller.log" 2>&1
    k -n ingress-nginx get pods -o wide > "$OUT/stalled-$N-pods.txt" 2>&1
    k -n ingress-nginx get events --sort-by=.lastTimestamp > "$OUT/stalled-$N-events.txt" 2>&1
    k -n ingress-nginx exec "$CPOD" -c controller -- wget -qO- "http://127.0.0.1:10245/debug/pprof/goroutine?debug=2" \
      > "$OUT/stalled-$N-goroutines.txt" 2>&1   # the controller's Go profiler (--profiling, port 10245)
    # patch 0005's record of the last configuration nginx refused, and the whole log from the node (kubectl logs shows
    # only the current file of a rotated container log)
    k -n ingress-nginx exec "$CPOD" -c controller -- cat /tmp/nginx/xbp-last-failed.txt > "$OUT/stalled-$N-last-failed.txt" 2>&1
    docker exec "$CLUSTER-control-plane" sh -c "for f in \$(ls -tr /var/log/pods/ingress-nginx_${CPOD}_*/controller/* 2>/dev/null); do zcat -f \"\$f\"; done" \
      > "$OUT/stalled-$N-controller-all.log" 2>&1
    echo "  the last Ingress never answered: evidence in $OUT/stalled-$N-*"
  fi
  echo "  apply ${apply_s} s, last Ingress live after ${live_s:-NOT within $LIVE_WAIT} s, ${apply_reloads} reload(s)"
  rs="[]"
  for r in $(seq 1 "$RESTARTS"); do
    old="$CPOD"; t0="$(now)"; s0="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    k -n ingress-nginx delete pod "$old" --wait=false >/dev/null
    CPOD=""; for _ in $(seq 1 120); do CPOD="$(cpod)"; [ -n "$CPOD" ] && [ "$CPOD" != "$old" ] && break; CPOD=""; sleep 1; done
    ready_s=""; for _ in $(seq 1 900); do [ -n "$CPOD" ] && ready "$CPOD" && { ready_s="$(since "$t0")"; break; }; sleep 1; done
    forward "$CPOD"; rlive_s=""
    for _ in $(seq 1 900); do answers "$CPOD" "$last" && { rlive_s="$(since "$t0")"; break; }; sleep 1; done
    pf_stop "$PFPID"
    [ -n "$rlive_s" ] || k -n ingress-nginx logs "$CPOD" -c controller --since-time="$s0" > "$OUT/stalled-$N-restart$r-controller.log" 2>&1
    if [ -n "$rlive_s" ]; then left=$(( 120 - ${rlive_s%.*} )); [ "$left" -gt 0 ] && sleep "$left"; fi
    rr="$(reloads "$CPOD" "$s0")"; mem="$(mem_mib "$CPOD")"
    echo "  restart $r: Ready after ${ready_s:-NOT within 15 min} s, last Ingress live after ${rlive_s:-NOT within 15 min} s, ${rr} reload(s) in 120 s, ${mem:-?} MiB"
    rs="$(python3 -c 'import json,sys; l=json.loads(sys.argv[1]); l.append({"ready_s": sys.argv[2] or None, "live_s": sys.argv[3] or None, "reloads_120s": int(sys.argv[4] or 0), "memory_mib": int(sys.argv[5] or 0)}); print(json.dumps(l))' "$rs" "$ready_s" "$rlive_s" "$rr" "${mem:-0}")"
  done
  results="$(python3 -c 'import json,sys; l=json.loads(sys.argv[1]); l.append({"ingresses": int(sys.argv[2]), "apply_s": sys.argv[3], "live_s": sys.argv[4] or None, "reloads_apply": int(sys.argv[5] or 0), "restarts": json.loads(sys.argv[6])}); print(json.dumps(l))' "$results" "$N" "$apply_s" "$live_s" "$apply_reloads" "$rs")"
done

echo "$results" | python3 -c 'import json,sys; json.dump({"image": sys.argv[1], "tls_every": int(sys.argv[2]), "crs_every": int(sys.argv[3]), "sizes": json.load(sys.stdin)}, open(sys.argv[4], "w"), indent=1)' \
  "$IMAGE" "$TLS_EVERY" "$CRS_EVERY" "$OUT/results.json"
python3 - "$OUT/results.json" > "$OUT/summary.md" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
print(f"Start-up at scale: `{r['image']}`, every {r['tls_every']}. Ingress with its own TLS Secret, every {r['crs_every']}. with the CRS\n")
print("| Ingresses | apply (webhook) | last live | reloads | restart: Ready | restart: last live | reloads in 120 s | memory |")
print("|---:|---:|---:|---:|---:|---:|---:|---:|")
for s in r["sizes"]:
    for i, x in enumerate(s["restarts"] or [{}]):
        head = [str(s["ingresses"]), f"{s['apply_s']} s", f"{s['live_s'] or '–'} s", str(s["reloads_apply"])] if i == 0 else ["", "", "", ""]
        print("| " + " | ".join(head + [f"{x.get('ready_s') or '–'} s", f"{x.get('live_s') or '–'} s", str(x.get("reloads_120s", "–")), f"{x.get('memory_mib', '–')} MiB"]) + " |")
PY
cat "$OUT/summary.md"
[ "${KEEP:-0}" = 1 ] || "$KIND" delete cluster --name "$CLUSTER" --kubeconfig "$KCFG" >/dev/null 2>&1
[ "$(kubectl config current-context 2>/dev/null || true)" = "$USER_CTX" ] && echo "kubectl context unchanged${USER_CTX:+: $USER_CTX}"
exit 0
}
