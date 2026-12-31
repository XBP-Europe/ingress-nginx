#!/usr/bin/env bash
# Reload and response-time comparison of controller images in a throwaway kind cluster (as the
# perf-tests of F5's NGINX Ingress Controller: reload times + load test). Same inputs as the smoke test
# (distribution/smoke/inputs: controller ConfigMap, the ModSecurity/CRS Ingresses demo/app + demo/app-admin)
# plus plain Ingresses up to the size of a mid-sized shared controller (31 Ingresses by default).
#
#   distribution/perf/run-perf.sh IMAGE [IMAGE...]
#       e.g. registry.k8s.io/ingress-nginx/controller:v1.15.1 localhost/ingress-nginx/controller:v1.15.19-dev.g1234abcd
#   ROUNDS=2 distribution/perf/run-perf.sh A B   run A B A B (medians over the rounds; evens out drift of the host)
#   KEEP=1 …                               keep the cluster afterwards
#
# Per image, in one cluster (same node, same backend):
#   reload   RELOADS times: add an Ingress, time until it answers (change → live) and the controller's own
#            reload time (log: "Configuration changes detected" → "Backend successfully reloaded",
#            including nginx -t and loading the CRS rules for every ModSecurity location)
#   load     fortio in the cluster → controller Service, HTTPS, CONC connections for DURATION:
#            max throughput and latency at a fixed QPS_FIXED, for a CRS host (app) and a plain host
#   memory   controller container (cgroup) after the reloads and after the load
# Results: distribution/perf/work/<timestamp>/ (JSON per image and round, summary.md). Numbers are for
# comparing images on the same machine, not absolute capacity: fortio, nginx and the backend share one node.
#
# Env: RELOADS=5 PLAIN=29 DURATION=20s CONC=16 QPS_FIXED=200 INPUTS=distribution/smoke/inputs KIND=
#      CHART=<chart dir>   default: distribution/chart/build-chart.sh of COMMIT (the chart with this
#      COMMIT=REV          repository's overlay)                                                    [HEAD]
# Uses its own kubeconfig (distribution/perf/kubeconfig); the current kubectl context is never touched.
{  # parsed as a whole before it runs: bash reads a script while executing it, and editing a running
   # script made it execute shifted code
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
REPO="$(git -C "$HERE" rev-parse --show-toplevel)"
KIND="${KIND:-$ROOT/smoke/bin/kind}"
CLUSTER=ingress-perf
KCFG="$HERE/kubeconfig"
CHART="${CHART:-}"
COMMIT_REV="${COMMIT:-HEAD}"
INPUTS="${INPUTS:-$ROOT/smoke/inputs}"
BACKEND_IMAGE=nginx:1.30-alpine
FORTIO_PIN=fortio/fortio:1.77.0@sha256:516a4d9369652532ce85c1a7bb7893478fb8deb8f984df01d0a7cd7bcc3afeec
FORTIO="${FORTIO_PIN%@*}"   # loaded into kind under its tag (imagePullPolicy Never), checked against the pin
HOST=app.example.test
RELOADS="${RELOADS:-5}"; PLAIN="${PLAIN:-29}"; DURATION="${DURATION:-20s}"; CONC="${CONC:-16}"; QPS_FIXED="${QPS_FIXED:-200}"
ROUNDS="${ROUNDS:-1}"; PF_HTTPS=18543
[ $# -ge 1 ] || { sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
[ -x "$KIND" ] || { echo "kind not found at $KIND" >&2; exit 1; }
OUT="$HERE/work/$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
if [ -z "$CHART" ]; then
  COMMIT_SHA="$(git -C "$REPO" rev-parse -q --verify "$COMMIT_REV^{commit}")" || { echo "COMMIT=$COMMIT_REV is no commit of $REPO" >&2; exit 2; }
  built="$("$ROOT/chart/build-chart.sh" --commit "$COMMIT_SHA" --out "$OUT/chart")" || { echo "chart build failed" >&2; exit 1; }
  CHART="$(sed -n 's/^CHART_DIR=//p' <<<"$built")"
  echo "chart of commit ${COMMIT_SHA:0:8}: $CHART"
fi
[ -d "$CHART" ] || { echo "chart not found at $CHART" >&2; exit 1; }
k() { kubectl --kubeconfig "$KCFG" "$@"; }
# Stops a port-forward started as `k … port-forward … & PF=$!`: $! is the subshell that runs the function k, and
# killing only that leaves kubectl running with the port, so the next port-forward fails ("address already in
# use") and requests keep reaching the pod the old one forwards to (startup-scale's first CI run, 2026-12-31).
pf_stop() { [ -n "${1:-}" ] || return 0; pkill -P "$1" 2>/dev/null || true; kill "$1" 2>/dev/null || true; wait "$1" 2>/dev/null || true; }
step() { printf '\n==> %s\n' "$*"; }
USER_CTX="$(kubectl config current-context 2>/dev/null || true)"
now_ms() { date +%s%3N; }

step "inputs $INPUTS"
for f in values-config.json ing-app.json ing-app-admin.json; do cp "$INPUTS/$f" "$OUT/$f" || exit 1; done
[ ! -f "$INPUTS/SNAPSHOT" ] || sed 's/^/  /' "$INPUTS/SNAPSHOT"
# the CRS host's first path: readiness and load go there (the backend answers 200 on every path)
APP_PATH="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["paths"][0])' "$OUT/ing-app.json")" ||
  { echo "no paths in $INPUTS/ing-app.json" >&2; exit 1; }
echo "  $PLAIN plain ingresses + app + app-admin; reloads $RELOADS; load $CONC connections × $DURATION; fixed $QPS_FIXED qps; rounds $ROUNDS"

# ------------------------------------------------------------ cluster (as smoke/kind-smoke.sh)
step "kind cluster $CLUSTER"
cat > "$OUT/kind-config.yaml" <<'EOF'
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
- role: control-plane
  kubeadmConfigPatches:
  - |
    kind: KubeletConfiguration
    localStorageCapacityIsolation: false
EOF
if ! grep -qx "$CLUSTER" < <("$KIND" get clusters 2>/dev/null); then
  "$KIND" create cluster --name "$CLUSTER" --kubeconfig "$KCFG" --config "$OUT/kind-config.yaml" --wait 120s || exit 1
fi
"$KIND" export kubeconfig --name "$CLUSTER" --kubeconfig "$KCFG" >/dev/null
docker image inspect "$BACKEND_IMAGE" >/dev/null 2>&1 || docker pull -q "$BACKEND_IMAGE" >/dev/null
docker pull -q "$FORTIO_PIN" >/dev/null && docker tag "$FORTIO_PIN" "$FORTIO" || exit 1
[ "$(docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$FORTIO" | grep -c "@${FORTIO_PIN#*@}")" -gt 0 ] ||
  { echo "$FORTIO is not the pinned digest" >&2; exit 1; }
for i in "$BACKEND_IMAGE" "$FORTIO"; do "$HERE/../smoke/kind-load.sh" "$KIND" "$CLUSTER" "$i" >/dev/null || exit 1; done
echo "node: $(docker exec "$CLUSTER-control-plane" nproc) CPUs, $(docker exec "$CLUSTER-control-plane" awk '/MemTotal/ {printf "%.0f GiB", $2/1048576}' /proc/meminfo)"

# ------------------------------------------------------------ backend, load generator, TLS
step "backend (a plain nginx answering 200 on every path) and fortio"
k create namespace demo --dry-run=client -o yaml | k apply -f - >/dev/null
cat > "$OUT/backend.yaml" <<EOF
apiVersion: v1
kind: ConfigMap
metadata: {name: app-backend, namespace: demo}
data:
  default.conf: |
    server {       # the CRS hosts: h2c (prior knowledge), as they have proxy-http-version "2" (production's)
      listen 8080;
      http2 on;
      location / { return 200 "ok\n"; }
    }
    server {       # the plain hosts (HTTP/1.1), on an address of their own: one backend address must not
      listen 8081; # serve both versions (distribution/README.md), nginx shares its keep-alive pool per address
      location / { return 200 "ok\n"; }
    }
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: app, namespace: demo}
spec:
  replicas: 1
  selector: {matchLabels: {app: app}}
  template:
    metadata: {labels: {app: app}}
    spec:
      containers:
      - name: nginx
        image: $BACKEND_IMAGE
        imagePullPolicy: IfNotPresent
        ports: [{containerPort: 8080}, {containerPort: 8081}]
        volumeMounts: [{name: conf, mountPath: /etc/nginx/conf.d}]
      volumes: [{name: conf, configMap: {name: app-backend}}]
---
apiVersion: v1
kind: Service
metadata: {name: app, namespace: demo}
spec: {selector: {app: app}, ports: [{name: h2c, port: 8080, targetPort: 8080}, {name: http, port: 8081, targetPort: 8081}]}
---
apiVersion: v1
kind: Pod
metadata: {name: fortio, namespace: default}
spec:
  containers:
  - name: fortio
    image: $FORTIO
    imagePullPolicy: Never
    args: [server]
EOF
k apply -f "$OUT/backend.yaml" >/dev/null || exit 1
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=$HOST" -addext "subjectAltName=DNS:$HOST" \
  -keyout "$OUT/tls.key" -out "$OUT/tls.crt" >/dev/null 2>&1
k -n demo create secret tls demo-tls --cert "$OUT/tls.crt" --key "$OUT/tls.key" --dry-run=client -o yaml | k apply -f - >/dev/null
k -n demo rollout status deploy/app --timeout=120s >/dev/null || exit 1
k wait --for=condition=Ready pod/fortio --timeout=120s >/dev/null || exit 1

ingresses_yaml() { # all ingresses: app + app-admin with the inputs' annotations, PLAIN plain hosts, extra host(s) in $@
  python3 - "$OUT" "$HOST" "$PLAIN" "$@" <<'PY'
import json, sys
out, host, plain, extra = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4:]
def ing(name, h, paths, ann=None, tls=False, port=8081):   # 8080 for the CRS hosts (h2c), 8081 HTTP/1.1
    spec = {"ingressClassName": "nginx", "rules": [{"host": h, "http": {"paths": [{"path": p, "pathType": "Prefix",
            "backend": {"service": {"name": "app", "port": {"number": port}}}} for p in paths]}}]}
    if tls: spec["tls"] = [{"hosts": [h], "secretName": "demo-tls"}]
    return {"apiVersion": "networking.k8s.io/v1", "kind": "Ingress",
            "metadata": {"name": name, "namespace": "demo", "annotations": ann or {}}, "spec": spec}
items = []
for n in ("app", "app-admin"):
    d = json.load(open(f"{out}/ing-{n}.json")); items.append(ing(n, host, d["paths"], d["annotations"], True, 8080))
items += [ing(f"p{i:02d}", f"p{i:02d}.perf.test", ["/"]) for i in range(1, plain + 1)]
items += [ing(e.split(".")[0], e, ["/"]) for e in extra]
print(json.dumps({"apiVersion": "v1", "kind": "List", "items": items}))
PY
}
code() { curl -sk -o /dev/null --max-time 2 --resolve "$1:$PF_HTTPS:127.0.0.1" -w '%{http_code}' "https://$1:$PF_HTTPS${2:-/}"; }
mem_mib() { k -n ingress-nginx exec "$CPOD" -c controller -- cat /sys/fs/cgroup/memory.current 2>/dev/null | awk '{printf "%.0f", $1/1048576}'; }
reload_ms() { # controller-internal duration of the last reload (klog timestamps)
  k -n ingress-nginx logs "$CPOD" -c controller 2>/dev/null | python3 -c '
import re, sys
det = ok = None
for l in sys.stdin:
    m = re.match(r"^[IWE]\d{4} (\d\d):(\d\d):(\d\d\.\d+)", l)
    if not m: continue
    t = int(m[1]) * 3600 + int(m[2]) * 60 + float(m[3])
    if "Configuration changes detected, backend reload required" in l: det, ok = t, None
    elif "Backend successfully reloaded" in l and det is not None: ok = t
if det is not None and ok is not None: print(round((ok - det) * 1000))'
}
run_load() { # scenario name, qps, url -> JSON summary line; fails without one (fortio's log: $OUT/load-…)
  # a fortio pod per load, its JSON read from the pod's log: through `kubectl exec` fortio's output got lost
  # (empty for every load after the first of a run, in CI)
  local ip pod="load-$1-$RANDOM" phase="" log="$OUT/load-$1-$tag-r$round.log"
  ip="$(k -n ingress-nginx get svc ingress-nginx-controller -o jsonpath='{.spec.clusterIP}')"
  k run "$pod" --restart=Never --image="$FORTIO" --image-pull-policy=Never -- \
    load -quiet -json - -https-insecure -resolve "$ip" -qps "$2" -c "$CONC" -t "$DURATION" "$3" >/dev/null || return 1
  for _ in $(seq 1 600); do
    phase="$(k get pod "$pod" -o jsonpath='{.status.phase}' 2>/dev/null)"
    case "$phase" in Succeeded|Failed) break ;; esac
    sleep 1
  done
  k logs "pod/$pod" > "$log" 2>&1; k delete pod "$pod" --wait=false >/dev/null 2>&1
  [ "$phase" = Succeeded ] || return 1
  python3 -c '
import json, sys
# the pod log holds stderr too, line by line between the result lines (log records, a text summary). The
# result is indented JSON: a line "{", indented lines, a line "}"; stderr lines start in column 0.
t = "\n".join(l for l in open(sys.argv[2]).read().splitlines() if l in ("{", "}") or l[:1] in (" ", "\t"))
d = json.loads(t)
h = d["DurationHistogram"]; p = {x["Percentile"]: x["Value"] for x in h.get("Percentiles", [])}
rc = d.get("RetCodes", {}); ok = rc.get("200", 0) + rc.get(200, 0); total = h["Count"]
print(json.dumps({"scenario": sys.argv[1], "qps": round(d["ActualQPS"], 1), "requests": total, "non200": total - ok,
  "p50_ms": round(p.get(50, 0) * 1000, 2), "p90_ms": round(p.get(90, 0) * 1000, 2), "p99_ms": round(p.get(99, 0) * 1000, 2)}))' "$1" "$log"
}

# ------------------------------------------------------------ per image and round
OVERALL=0
for round in $(seq 1 "$ROUNDS"); do
for IMAGE in "$@"; do
  step "round $round: $IMAGE"
  docker image inspect "$IMAGE" >/dev/null 2>&1 || docker pull -q "$IMAGE" >/dev/null || { echo "cannot get $IMAGE" >&2; OVERALL=1; continue; }
  "$HERE/../smoke/kind-load.sh" "$KIND" "$CLUSTER" "$IMAGE" >/dev/null || { echo "cannot load $IMAGE" >&2; OVERALL=1; continue; }
  reg="${IMAGE%%/*}"; rest="${IMAGE#*/}"; repo="${rest%:*}"; tag="${IMAGE##*:}"
  k delete ingress -n demo --all >/dev/null 2>&1
  helm --kubeconfig "$KCFG" upgrade --install ingress-nginx "$CHART" -n ingress-nginx --create-namespace \
    -f "$OUT/values-config.json" \
    --set controller.image.registry="$reg" --set controller.image.image="$repo" --set controller.image.tag="$tag" \
    --set controller.image.digest="" --set controller.image.pullPolicy=IfNotPresent --set controller.image.chroot=false \
    --set controller.service.type=ClusterIP --set controller.admissionWebhooks.enabled=false \
    --wait --timeout 240s >/dev/null || { echo "helm install failed" >&2; OVERALL=1; continue; }
  k -n ingress-nginx rollout status deploy/ingress-nginx-controller --timeout=180s >/dev/null
  CPOD=""; for _ in $(seq 1 60); do
    CPOD="$(k -n ingress-nginx get pods -l app.kubernetes.io/component=controller -o json | python3 -c '
import sys,json; img=sys.argv[1]; items=json.load(sys.stdin)["items"]
old=[p for p in items if p["spec"]["containers"][0]["image"]!=img]
new=[p["metadata"]["name"] for p in items if p["spec"]["containers"][0]["image"]==img and not p["metadata"].get("deletionTimestamp")]
print(new[0] if new and not old else "")' "$IMAGE")"; [ -n "$CPOD" ] && break; sleep 2; done
  [ -n "$CPOD" ] || { echo "no controller pod running $IMAGE" >&2; OVERALL=1; continue; }
  ingresses_yaml | k apply -f - >/dev/null || { echo "apply ingresses failed" >&2; OVERALL=1; continue; }
  k -n ingress-nginx port-forward "pod/$CPOD" $PF_HTTPS:443 > "$OUT/port-forward-$tag-r$round.log" 2>&1 & PF=$!
  last="p$(printf %02d "$PLAIN").perf.test"; ready=""
  for _ in $(seq 1 90); do [ "$(code "$HOST" "$APP_PATH")" = 200 ] && [ "$(code "$last")" = 200 ] && { ready=1; break; }; sleep 1; done
  if [ -z "$ready" ]; then  # why not: the answers, port-forward, pods, Ingresses, the controller's log (kept in $OUT)
    diag="$OUT/not-served-$tag-r$round.txt"
    { echo "answers: $HOST$APP_PATH $(code "$HOST" "$APP_PATH"), $last $(code "$last")"
      echo "port-forward: $(kill -0 $PF 2>/dev/null && echo running || echo exited)"; cat "$OUT/port-forward-$tag-r$round.log"
      k get pods,svc,endpointslices,ingress -A -o wide; k -n ingress-nginx logs "$CPOD" -c controller --tail=60
    } > "$diag" 2>&1
    echo "ingresses not served:" >&2; tail -n 100 "$diag" | sed 's/^/  /' >&2
    pf_stop "$PF"; OVERALL=1; continue
  fi
  sleep 8   # let the initial reloads finish
  echo "  $(k get ingress -n demo --no-headers | wc -l) ingresses served; last initial reload $(reload_ms) ms"

  live=(); rel=()
  for i in $(seq 1 "$RELOADS"); do
    h="r$round$i-$(date +%s).perf.test"
    t0="$(now_ms)"; ingresses_yaml "$h" | k apply -f - >/dev/null
    t1=""; for _ in $(seq 1 600); do [ "$(code "$h")" = 200 ] && { t1="$(now_ms)"; break; }; sleep 0.1; done
    sleep 1; r="$(reload_ms)"
    live+=("${t1:+$(( t1 - t0 ))}"); rel+=("${r:-}")
    printf '  reload %d: change → live %s ms, controller reload %s ms\n' "$i" "${t1:+$(( t1 - t0 ))}" "${r:-?}"
    sleep 4   # the controller rate-limits syncs; keep reloads apart
  done
  mem_reload="$(mem_mib)"
  printf '  memory after reloads: %s MiB\n' "$mem_reload"

  k exec fortio -- fortio load -quiet -https-insecure -resolve "$(k -n ingress-nginx get svc ingress-nginx-controller -o jsonpath='{.spec.clusterIP}')" \
    -qps 0 -c "$CONC" -t 5s "https://$HOST$APP_PATH" >/dev/null 2>&1   # warm-up
  scen=()
  for s in "crs-max 0 https://$HOST$APP_PATH?q=hello" "plain-max 0 https://p01.perf.test/" \
           "crs-fixed $QPS_FIXED https://$HOST$APP_PATH?q=hello" "plain-fixed $QPS_FIXED https://p01.perf.test/"; do
    read -r sname sqps surl <<<"$s"
    if j="$(run_load "$sname" "$sqps" "$surl")" && [ -n "$j" ]; then
      scen+=("$j")
      echo "$j" | python3 -c 'import json,sys;d=json.load(sys.stdin);print("  %-12s %8.1f req/s  p50 %6.2f  p90 %6.2f  p99 %6.2f ms  non-200 %d" % (d["scenario"],d["qps"],d["p50_ms"],d["p90_ms"],d["p99_ms"],d["non200"]))'
    else
      echo "  $sname: no result; fortio's log:" >&2; tail -n 5 "$OUT/load-$sname-$tag-r$round.log" 2>/dev/null | sed 's/^/    /' >&2
      OVERALL=1
    fi
  done
  mem_load="$(mem_mib)"
  printf '  memory after load: %s MiB\n' "$mem_load"
  pf_stop "$PF"
  python3 - "$OUT/result-$round-$(echo "$tag" | tr -c 'A-Za-z0-9.-' _).json" "$IMAGE" "$round" "$mem_reload" "$mem_load" \
    "${live[*]}" "${rel[*]}" "${scen[@]}" <<'PY'
import json, sys
f, image, rnd, mr, ml, live, rel, *scen = sys.argv[1:]
nums = lambda s: [int(x) for x in s.split()]
json.dump({"image": image, "round": int(rnd), "mem_after_reloads_mib": int(mr or 0), "mem_after_load_mib": int(ml or 0),
           "change_to_live_ms": nums(live), "reload_ms": nums(rel), "scenarios": [json.loads(s) for s in scen]}, open(f, "w"), indent=2)
PY
done
done

# ------------------------------------------------------------ summary
step "summary ($OUT/summary.md)"
python3 - "$OUT" "$@" > "$OUT/summary.md" <<'PY'
import glob, json, statistics as st, sys
out, images = sys.argv[1], sys.argv[2:]
res = [json.load(open(f)) for f in sorted(glob.glob(f"{out}/result-*.json"))]
med = lambda xs: round(st.median(xs), 1) if xs else None
print(f"# Perf comparison {out.rsplit('/', 1)[-1]}\n")
print("| | " + " | ".join(f"`{i.rsplit('/', 1)[-1]}`" for i in images) + " |")
print("|---|" + "---|" * len(images))
def row(label, fn):
    vals = []
    for i in images:
        rs = [r for r in res if r["image"] == i]
        try: vals.append(str(fn(rs)))
        except Exception: vals.append("–")
    print(f"| {label} | " + " | ".join(vals) + " |")
row("controller reload, median ms", lambda rs: med([x for r in rs for x in r["reload_ms"]]))
row("change → live, median ms", lambda rs: med([x for r in rs for x in r["change_to_live_ms"]]))
for s in ("crs-max", "plain-max", "crs-fixed", "plain-fixed"):
    pick = lambda rs, k: med([x[k] for r in rs for x in r["scenarios"] if x["scenario"] == s])
    row(f"{s}: req/s", lambda rs: pick(rs, "qps"))
    row(f"{s}: p50 / p99 ms", lambda rs: f"{pick(rs, 'p50_ms')} / {pick(rs, 'p99_ms')}")
    row(f"{s}: non-200", lambda rs: sum(x["non200"] for r in rs for x in r["scenarios"] if x["scenario"] == s))
row("memory after reloads, MiB", lambda rs: med([r["mem_after_reloads_mib"] for r in rs]))
row("memory after load, MiB", lambda rs: med([r["mem_after_load_mib"] for r in rs]))
print(f"\n{len(res)} runs; medians over rounds. Same kind node for all images — compare, do not read as capacity.")
PY
cat "$OUT/summary.md"
runs="$(find "$OUT" -maxdepth 1 -name 'result-*.json' | wc -l)"   # no run may go missing from the medians
[ "$runs" -eq $(( ROUNDS * $# )) ] || { echo "only $runs of $(( ROUNDS * $# )) runs have results" >&2; OVERALL=1; }

if [ "${KEEP:-0}" != 1 ]; then step "delete cluster"; "$KIND" delete cluster --name "$CLUSTER" --kubeconfig "$KCFG" >/dev/null; fi
[ "$(kubectl config current-context 2>/dev/null || true)" = "$USER_CTX" ] && echo "kubectl context unchanged: $USER_CTX"
exit $OVERALL
}
