#!/usr/bin/env bash
# Smoke-test ingress-nginx controller images in a throwaway kind cluster: this repository's Helm chart with
# the overlay in distribution/chart/, and the inputs in smoke/inputs/ (synthetic: a controller ConfigMap with
# GeoIP2, two Ingresses on one host with snippets, ModSecurity/CRS and h2c to the backend, and an Ingress
# with regex paths and client certificates).
#
#   ./kind-smoke.sh IMAGE [IMAGE...]      e.g. localhost/ingress-nginx/controller:v1.15.19-dev.g0123abcd
#   KEEP=1 ./kind-smoke.sh IMAGE          keep the cluster afterwards
#   COMMIT=REV ./kind-smoke.sh IMAGE      the chart from that commit of this repository [HEAD]
#   CHART=DIR ./kind-smoke.sh IMAGE       use this chart directory instead of building one
#   CERTGEN=IMAGE ./kind-smoke.sh IMAGE   use this kube-webhook-certgen for the admission webhook jobs
#                                         (default: the image the chart's values pin)
#   INPUTS=DIR ./kind-smoke.sh IMAGE      other inputs than smoke/inputs/ (same file names)
#   UPDATE_SNAPSHOT=1 ./kind-smoke.sh IMAGE     write the generated nginx.conf as smoke/snapshots/nginx.conf
#   MIRROR_CHECK=force ./kind-smoke.sh IMAGE    run the CVE-2026-116472 check on an image without its fix
#                                               too (a negative control: it fails, backends wiped)
#   H2C=1 ./kind-smoke.sh IMAGE                 also test HTTP/2 to the backend (proxy-http-version "2" on
#                                               both Ingresses; needs nginx >= 1.29.4 and xbp patch 0001)
#   NODE_IMAGE=kindest/node:… ./kind-smoke.sh IMAGE   another Kubernetes version (default pinned below)
#   RECOVERY=0|all ./kind-smoke.sh IMAGE        recovery checks (nginx master killed, controller pod deleted):
#                                               0 skips them, all adds a restart of the kind node
#   REGEX_CHECK=force ./kind-smoke.sh IMAGE     run the invalid-regex-path check on an image without xbp
#                                               patch 0016 too (a negative control: reloads freeze until removed)
#   NAMED_GROUP_CHECK=force ./kind-smoke.sh IMAGE  run the named-group check on an image without it (a negative
#                                               control: the webhook accepts it; removed again at once)
#   COLLISION_CHECK=force ./kind-smoke.sh IMAGE count the upstream-name-collision checks on an image without
#                                               xbp patch 0010 too
#   DIAG_DIR=DIR ./kind-smoke.sh IMAGE          when a check fails, keep the evidence in DIR/<tag>/: the failed
#                                               checks with their times, the controller's logs (also from before
#                                               the recovery checks replace its container and pod), nginx.conf,
#                                               the Ingresses, pods and events, and the checks' request lists.
#                                               Synthetic inputs only: no Secrets and no kubeconfig.
#
# Needs docker, kind (smoke/bin/kind, from fetch-tools.sh, or KIND=…), kubectl (for the cluster itself its node image's), helm, openssl, curl, python3.
#
# Config snapshot (as the template snapshot tests of F5's NIC): the nginx.conf the controller generates
# for these inputs, normalized (machine-specific lines), must equal smoke/snapshots/nginx.conf — so a new
# base release, a chart or an input change shows exactly what changes in the config. On a difference the
# check fails and the diff is printed; review it and commit the new snapshot (UPDATE_SNAPSHOT=1).
#
# Uses its own kubeconfig (smoke/kubeconfig): the current kubectl context is never touched, and no cluster
# but the kind one is read.
{  # parsed as a whole before it runs: bash reads a script while executing it, and editing a running
   # script made it execute shifted code
set -uo pipefail
# grep -q at the end of a pipe exits at its first match, and the writer's SIGPIPE then fails the pipe under
# pipefail (ShellCheck SC2337): has reads all of its input and only answers whether a line matched
has() { grep "$@" >/dev/null; }

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KIND="${KIND:-$HERE/bin/kind}"
[ -x "$KIND" ] || KIND="$(command -v kind || true)"
CLUSTER=ingress-smoke
KCFG="$HERE/kubeconfig"
WORK="$HERE/work"
INPUTS="${INPUTS:-$HERE/inputs}"
# The chart (charts/ingress-nginx of COMMIT + the overlay in distribution/chart/), built unless CHART is
# given — so the overlay's defaults (preStop, PDB policy, PriorityClass, GeoIP2 flag, certgen …) are tested too.
CHART="${CHART:-}"
BACKEND_IMAGE=nginx:1.30-alpine
HOST=app.example.test
PF_HTTPS=18443; PF_HTTP=18080
[ $# -ge 1 ] || { sed -n '2,/^{  # parsed/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 2; }
[ -n "$KIND" ] && [ -x "$KIND" ] || { echo "kind not found (smoke/fetch-tools.sh smoke/bin, or KIND=…)" >&2; exit 1; }
mkdir -p "$WORK"
if [ -z "$CHART" ]; then
  built="$("$HERE/../chart/build-chart.sh" --commit "${COMMIT:-HEAD}" --out "$WORK/chart")" || { echo "chart build failed" >&2; exit 1; }
  CHART="$(sed -n 's/^CHART_DIR=//p' <<<"$built")"; echo "$built" | head -1
fi
[ -f "$CHART/values.yaml" ] || { echo "no chart at '$CHART'" >&2; exit 1; }
# certgen for the admission webhook jobs: CERTGEN, or the image (and digest) the chart's values pin. The kind
# node may not be able to pull it (a private registry, no network): it is pulled here and loaded below.
CERTGEN_DIGEST=""
if [ -z "${CERTGEN:-}" ]; then
  read -r CERTGEN CERTGEN_DIGEST < <(python3 - "$CHART/values.yaml" <<'PYV'
import re, sys
v = open(sys.argv[1]).read()
b = v[v.index("\n  admissionWebhooks:\n"):]
b = b[b.index("\n    patch:\n"):]
b = b[b.index("\n      image:\n"):]
lines = []
for l in b.split("\n")[2:]:
    if l.strip() and not l.startswith("        "): break
    lines.append(l)
def g(k):
    for l in lines:
        m = re.match(r'^        %s: *"?([^"\s#]+)' % k, l)
        if m: return m.group(1)
    return ""
reg = g("registry") or re.search(r"(?m)^global:\n  image:\n(?:    .*\n)*?    registry: *(\S+)", v).group(1)
print(f"{reg}/{g('image')}:{g('tag')}", g("digest"))
PYV
)
  [ -n "$CERTGEN" ] || { echo "cannot read the certgen image from $CHART/values.yaml" >&2; exit 1; }
fi
docker image inspect "$CERTGEN" >/dev/null 2>&1 || docker pull -q "$CERTGEN" >/dev/null || { echo "cannot pull $CERTGEN" >&2; exit 1; }
if [ -n "$CERTGEN_DIGEST" ] && ! docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$CERTGEN" |
    has -x "${CERTGEN%:*}@$CERTGEN_DIGEST"; then
  echo "$CERTGEN is not $CERTGEN_DIGEST (the digest the chart's values pin)" >&2; exit 1
fi

KUBECTL=kubectl   # until the cluster is up; then the node's own kubectl, of the cluster's version (below)
k() { "$KUBECTL" --kubeconfig "$KCFG" "$@"; }
# Stops a port-forward started as `k … port-forward … & PF=$!`: $! is the subshell that runs the function k, and
# killing only that leaves kubectl running with the port, so the next port-forward fails ("address already in
# use") and requests keep reaching the pod the old one forwards to (startup-scale's first CI run, 2026-12-31).
pf_stop() { [ -n "${1:-}" ] || return 0; pkill -P "$1" 2>/dev/null || true; kill "$1" 2>/dev/null || true; wait "$1" 2>/dev/null || true; }
# A file of the controller pod, whole: a kubectl exec stream can lose its tail when the remote process exits, so
# the content is checked against the pod's own sha256 (3 tries: a reload may also rewrite the file in between).
podfile() { # POD PATH -> the file on stdout, or nothing and an error
  local want
  for _ in 1 2 3; do
    want="$(k -n ingress-nginx exec "$1" -c controller -- sha256sum "$2" 2>/dev/null | cut -d' ' -f1)"
    k -n ingress-nginx exec "$1" -c controller -- cat "$2" > "$WORK/podfile" 2>/dev/null
    [ -n "$want" ] && [ "$(sha256sum < "$WORK/podfile" | cut -d' ' -f1)" = "$want" ] && { cat "$WORK/podfile"; return 0; }
    sleep 2
  done
  echo "$2 of $1 did not arrive whole in 3 reads (sha256 in the pod: ${want:-none})" >&2; return 1
}

SNAPSHOT_DIR="$HERE/snapshots"
# Machine- and run-specific lines of the generated nginx.conf: worker count and limits (CPUs, ulimit of
# the host), the cluster DNS IP, the checksum, certificate hashes (the test certificate is new per run).
normalize_conf() {
  sed -E -e '/^# Configuration checksum:/d' \
    -e 's/^(\s*worker_processes)\s+[0-9]+;/\1 <cpus>;/' \
    -e 's/^(\s*worker_cpu_affinity)\s+.*;/\1 <affinity>;/' \
    -e 's/^(\s*worker_rlimit_nofile)\s+[0-9]+;/\1 <nofile>;/' \
    -e 's/^(\s*worker_connections)\s+[0-9]+;/\1 <connections>;/' \
    -e 's/^(\s*resolver)\s+[][0-9a-f.:]+/\1 <cluster-dns>/' \
    -e 's/(# PEM sha: )[0-9a-f]+/\1<sha>/' \
    -e 's/^(\s*return 200 ")[0-9]{15,20}(";)$/\1<generation>\2/' \
    -e 's/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/<uid>/g' \
    -e 's/\$(allowlist|limit)_[A-Za-z0-9+\/=]{20,}/$\1_<b64-uid>/g' | cat -s
}
USER_CTX="$(kubectl config current-context 2>/dev/null || true)"   # the user's context: only compared, never used
step() { printf '\n==> %s\n' "$*"; }
RUN_START="$(date -u +%Y-%m-%dT%H:%M:%SZ)"   # a kept cluster's controller log also holds earlier runs

# ------------------------------------------------------------ inputs
step "inputs from $INPUTS"
for f in values-config.json ing-app.json ing-app-admin.json; do cp "$INPUTS/$f" "$WORK/$f" || exit 1; done
cp "$INPUTS/ing-api.json" "$WORK/ing-api.json" 2>/dev/null || rm -f "$WORK/ing-api.json"
echo "controller config keys: $(python3 -c "import json;print(len(json.load(open('$WORK/values-config.json'))['controller']['config']))"); app paths: $(python3 -c "import json;print(json.load(open('$WORK/ing-app.json'))['paths'])"); app-admin paths: $(python3 -c "import json;print(json.load(open('$WORK/ing-app-admin.json'))['paths'])")"

# ------------------------------------------------------------ cluster
step "kind cluster $CLUSTER (kubeconfig $KCFG)"
# On a ZFS-backed Docker storage (a dataset mounted as the kind node's /var) the kubelet's cAdvisor cannot
# identify the filesystem ("failed to get rootfs info: cannot find filesystem info for device …") and never
# starts. Disabling local storage capacity isolation (ephemeral-storage limits, irrelevant for a smoke test)
# skips that rootfs lookup.
cat > "$WORK/kind-config.yaml" <<'EOF'
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
- role: control-plane
  kubeadmConfigPatches:
  - |
    kind: KubeletConfiguration
    localStorageCapacityIsolation: false
EOF
# The Kubernetes version, pinned by digest (from the kind v0.33.0 release notes) instead of kind's default,
# which moves with every kind release; another one with NODE_IMAGE=kindest/node:<version>@<digest>, e.g. the
# previous minor v1.36.4 with sha256:099e049362a1526b2db71494e1947aae99bd16290d7c895f2b7ea312e3cbfaed (not
# written as one reference here: Renovate would update this example to the default)
NODE_IMAGE="${NODE_IMAGE:-kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}"
if ! "$KIND" get clusters 2>/dev/null | has -x "$CLUSTER"; then
  "$KIND" create cluster --name "$CLUSTER" --kubeconfig "$KCFG" --config "$WORK/kind-config.yaml" --image "$NODE_IMAGE" --wait 120s || exit 1
fi
"$KIND" export kubeconfig --name "$CLUSTER" --kubeconfig "$KCFG" >/dev/null
[ "$(kubectl config current-context 2>/dev/null || true)" = "$USER_CTX" ] || { echo "current kubectl context changed!" >&2; exit 1; }
# kubectl of the cluster's own version, the node image's: one kubectl for every minor of the matrix (1.34 to
# 1.38) would be outside kubectl's version skew of one minor (kubernetes.io/releases/version-skew-policy)
if docker cp "$CLUSTER-control-plane:/usr/bin/kubectl" "$WORK/kubectl-node" >/dev/null 2>&1 &&
   "$WORK/kubectl-node" version --client >/dev/null 2>&1; then
  KUBECTL="$WORK/kubectl-node"
else
  echo "the node image has no usable kubectl: $(command -v kubectl) instead" >&2
fi
k version -o json 2>/dev/null | python3 -c 'import json,sys; v=json.load(sys.stdin)
print("kubectl %s, Kubernetes %s" % (v["clientVersion"]["gitVersion"], v.get("serverVersion", {}).get("gitVersion", "?")))' || true
docker image inspect "$BACKEND_IMAGE" >/dev/null 2>&1 || docker pull -q "$BACKEND_IMAGE" >/dev/null
"$HERE/kind-load.sh" "$KIND" "$CLUSTER" "$BACKEND_IMAGE" >/dev/null || { echo "cannot load $BACKEND_IMAGE" >&2; exit 1; }

# ------------------------------------------------------------ backend imitating a Java application server
step "backend (nginx imitating a Java backend (WildFly): redirect and cookie flags from X-Forwarded-Proto)"
k create namespace demo --dry-run=client -o yaml | k apply -f - >/dev/null
cat > "$WORK/backend.yaml" <<'EOF'
apiVersion: v1
kind: ConfigMap
metadata: {name: app-backend, namespace: demo}
data:
  default.conf: |
    # as a WildFly configured for it: session cookies secure (over https via X-Forwarded-Proto) + SameSite=Lax
    map $http_x_forwarded_proto $cookie_secure { https "; secure"; default ""; }
    server {
      listen 8080;
      http2 on;    # also h2c (prior knowledge) on the same port, as WildFly with enable-http2="true"
      # WildFly with proxy-address-forwarding builds Location from X-Forwarded-Proto
      location = /portal { return 302 $http_x_forwarded_proto://$host/portal/; }
      location /portal/ {
        add_header Set-Cookie "JSESSIONID=app123; path=/portal$cookie_secure; HttpOnly; SameSite=Lax" always;
        add_header X-XSS-Protection "1; mode=block" always;
        add_header X-Backend-Protocol $server_protocol always;
        add_header X-Backend-XFF "$http_x_forwarded_for" always;
        add_header X-Backend-Real-IP "$http_x_real_ip" always;
        add_header X-Backend-Connection "[$http_connection]" always;
        add_header X-Backend-Upgrade "[$http_upgrade]" always;
        add_header X-Backend-Request-URI $request_uri always;
        return 200 "portal\n";
      }
      location /admin/ {
        add_header Set-Cookie "JSESSIONID=adm456; path=/admin$cookie_secure; HttpOnly; SameSite=Lax" always;
        add_header X-Backend-Protocol $server_protocol always;
        return 200 "admin\n";
      }
      location /console/ { return 200 "console\n"; }
      # external-auth test (auth-url): 200 with the right header, else 401
      location = /auth-check { if ($http_x_smoke_auth = "ok") { return 200; } return 401; }
      location /auth-test/ { add_header X-Backend-Request-URI $request_uri always; return 200 "authed\n"; }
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
        image: nginx:1.30-alpine
        imagePullPolicy: IfNotPresent
        ports: [{containerPort: 8080}]
        volumeMounts: [{name: conf, mountPath: /etc/nginx/conf.d}]
      volumes: [{name: conf, configMap: {name: app-backend}}]
---
apiVersion: v1
kind: Service
metadata: {name: app, namespace: demo}
spec: {selector: {app: app}, ports: [{port: 8080, targetPort: 8080}]}
EOF
k apply -f "$WORK/backend.yaml" >/dev/null
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=$HOST" -addext "subjectAltName=DNS:$HOST" \
  -keyout "$WORK/tls.key" -out "$WORK/tls.crt" >/dev/null 2>&1
k -n demo create secret tls demo-tls --cert "$WORK/tls.crt" --key "$WORK/tls.key" --dry-run=client -o yaml | k apply -f - >/dev/null
k -n demo rollout status deploy/app --timeout=120s >/dev/null || exit 1
# Client certificates for the api check: a CA in the controller's /shared/client-truststore.pem (as a
# deployment that mounts a trust store there), a client certificate it issued and a self-signed one. Kept for
# 30 days: a kept cluster (KEEP=1) reloads the mounted file only after a while.
if ! openssl x509 -checkend 86400 -noout -in "$WORK/mtls-ca.crt" >/dev/null 2>&1 || [ ! -s "$WORK/mtls-unknown.crt" ]; then
  ec=(-newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes)
  openssl req -x509 "${ec[@]}" -days 30 -subj "/O=Smoke Trust/CN=Smoke Client CA" -addext basicConstraints=critical,CA:TRUE \
    -addext keyUsage=critical,keyCertSign,cRLSign -keyout "$WORK/mtls-ca.key" -out "$WORK/mtls-ca.crt" >/dev/null 2>&1
  openssl req "${ec[@]}" -subj "/C=DE/O=Smoke Client/CN=smoke-client" -keyout "$WORK/mtls-client.key" -out "$WORK/mtls-client.csr" >/dev/null 2>&1
  openssl x509 -req -in "$WORK/mtls-client.csr" -CA "$WORK/mtls-ca.crt" -CAkey "$WORK/mtls-ca.key" -days 30 \
    -extfile <(printf 'extendedKeyUsage=clientAuth\n') -out "$WORK/mtls-client.crt" >/dev/null 2>&1
  openssl req -x509 "${ec[@]}" -days 30 -subj "/O=Unknown/CN=unknown-client" -keyout "$WORK/mtls-unknown.key" -out "$WORK/mtls-unknown.crt" >/dev/null 2>&1
fi
k create namespace ingress-nginx --dry-run=client -o yaml | k apply -f - >/dev/null
k -n ingress-nginx create configmap smoke-truststore --from-file=client-truststore.pem="$WORK/mtls-ca.crt" --dry-run=client -o yaml | k apply -f - >/dev/null
cat > "$WORK/values-smoke.yaml" <<'EOF'
controller:   # a trust store at /shared, with the smoke CA
  extraVolumes: [{name: shared-volume, configMap: {name: smoke-truststore}}]
  extraVolumeMounts: [{name: shared-volume, mountPath: /shared, readOnly: true}]
EOF

ingress_yaml() { # $1 name  -> Ingress with the inputs' annotations and paths
  python3 - "$WORK/ing-$1.json" "$1" "$HOST" <<'PY'
import sys,json
spec=json.load(open(sys.argv[1])); name,host=sys.argv[2],sys.argv[3]
doc={"apiVersion":"networking.k8s.io/v1","kind":"Ingress",
     "metadata":{"name":name,"namespace":"demo","annotations":spec["annotations"]},
     "spec":{"ingressClassName":"nginx","tls":[{"hosts":[host],"secretName":"demo-tls"}],
             "rules":[{"host":host,"http":{"paths":[{"path":p,"pathType":"Prefix",
               "backend":{"service":{"name":"app","port":{"number":8080}}}} for p in spec["paths"]]}}]}}
print(json.dumps(doc))
PY
}

# ------------------------------------------------------------ per image
OVERALL=0
for IMAGE in "$@"; do
  # an image of another architecture runs under QEMU (a reload with CRS ~35 s instead of ~12 s, and they
  # queue): every wait for a reload gets 5× the time
  slow=1; [ "$(docker image inspect --format '{{.Architecture}}' "$IMAGE" 2>/dev/null)" = "$(docker version --format '{{.Server.Arch}}')" ] || slow=5
  step "controller image $IMAGE"
  "$HERE/kind-load.sh" "$KIND" "$CLUSTER" "$IMAGE" >/dev/null || { echo "cannot load $IMAGE" >&2; OVERALL=1; continue; }
  reg="${IMAGE%%/*}"; rest="${IMAGE#*/}"; repo="${rest%:*}"; tag="${IMAGE##*:}"
  cg=()
  if [ -n "${CERTGEN:-}" ]; then  # the kind node may not reach its registry: load it
    "$HERE/kind-load.sh" "$KIND" "$CLUSTER" "$CERTGEN" >/dev/null || { echo "cannot load $CERTGEN" >&2; OVERALL=1; continue; }
    c_rest="${CERTGEN#*/}"
    cg=(--set "controller.admissionWebhooks.patch.image.registry=${CERTGEN%%/*}" --set "controller.admissionWebhooks.patch.image.image=${c_rest%:*}"
        --set "controller.admissionWebhooks.patch.image.tag=${CERTGEN##*:}" --set controller.admissionWebhooks.patch.image.digest=)
  fi
  helm --kubeconfig "$KCFG" upgrade --install ingress-nginx "$CHART" -n ingress-nginx --create-namespace "${cg[@]}" \
    -f "$WORK/values-config.json" -f "$WORK/values-smoke.yaml" \
    --set controller.image.registry="$reg" --set controller.image.image="$repo" --set controller.image.tag="$tag" \
    --set controller.image.digest="" --set controller.image.pullPolicy=IfNotPresent --set controller.image.chroot=false \
    --set controller.service.type=ClusterIP --set controller.admissionWebhooks.enabled=true \
    --wait --timeout 240s >/dev/null || { echo "helm install failed" >&2; OVERALL=1; continue; }
  k -n ingress-nginx rollout status deploy/ingress-nginx-controller --timeout=180s >/dev/null
  # With several images in one cluster the previous controller pod can still be terminating:
  # wait until only pods running $IMAGE remain, and use that one (not simply items[0]).
  pick_pod() { k -n ingress-nginx get pods -l app.kubernetes.io/component=controller -o json | python3 -c '
import sys,json; img=sys.argv[1]; items=json.load(sys.stdin)["items"]
old=[p for p in items if p["spec"]["containers"][0]["image"]!=img]
new=[p["metadata"]["name"] for p in items if p["spec"]["containers"][0]["image"]==img and not p["metadata"].get("deletionTimestamp")]
print(new[0] if new and not old else "")' "$IMAGE"; }
  CPOD=""; for _ in $(seq 1 60); do CPOD="$(pick_pod)"; [ -n "$CPOD" ] && break; sleep 2; done
  [ -n "$CPOD" ] || { echo "no controller pod running $IMAGE" >&2; OVERALL=1; continue; }
  echo "controller pod $CPOD running $(k -n ingress-nginx get pod "$CPOD" -o jsonpath='{.spec.containers[0].image}')"
  # app first and older (as when they were created on different days): the controller orders Ingresses by
  # creation time, equal timestamps by name descending — created in the same second, app-admin would own the
  # host's catch-all location "/" and the nginx.conf snapshot would depend on the clock.
  for ing in app app-admin; do ingress_yaml "$ing" | k apply -f - >/dev/null || { echo "apply $ing failed" >&2; OVERALL=1; }; [ "$ing" = app ] && sleep 2; done
  k -n ingress-nginx port-forward "svc/ingress-nginx-controller" $PF_HTTPS:443 $PF_HTTP:80 >/dev/null 2>&1 & PF=$!
  for _ in $(seq 1 30); do curl -sk -o /dev/null --max-time 2 "https://127.0.0.1:$PF_HTTPS/" && break; sleep 1; done
  S="--resolve $HOST:$PF_HTTPS:127.0.0.1 --resolve $HOST:$PF_HTTP:127.0.0.1"
  # Both ingresses must be in the controller's config before checking (app-admin can lag behind app).
  t0=$(date +%s); routed=""
  for _ in $(seq 1 45); do
    a=$(curl -sk -o /dev/null --max-time 3 $S -w '%{http_code}' https://$HOST:$PF_HTTPS/portal/login.do)
    b=$(curl -sk -o /dev/null --max-time 3 $S -w '%{http_code}' https://$HOST:$PF_HTTPS/admin/)
    [ "$a" = 200 ] && [ "$b" = 200 ] && { routed=" "; break; }; sleep 2
  done
  echo "  routes ready after $(( $(date +%s) - t0 ))s${routed:-: NOT all routed (app $a, app-admin $b)}"
  pass=0; fail=0
  conf_diff=""
  : > "$WORK/fails-$tag.txt"; rm -f "$WORK/controller-$tag-"*.log   # an earlier run's (KEEP=1, local)
  check() { if [ "$2" = ok ]; then pass=$((pass+1)); printf '  PASS  %-44s %s\n' "$1" "$3"; else fail=$((fail+1)); printf '  FAIL  %-44s %s\n' "$1" "$3"
            printf '%s  %s: %s\n' "$(date -u +%H:%M:%S)" "$1" "$3" >> "$WORK/fails-$tag.txt"; fi; }
  # the controller's log of this run, the current container's and the one before a restart (DIAG_DIR)
  keep_logs() { # label
    k -n ingress-nginx logs "$CPOD" -c controller --since-time="$RUN_START" > "$WORK/controller-$tag-$1.log" 2>&1 || true
    k -n ingress-nginx logs "$CPOD" -c controller --previous > "$WORK/controller-$tag-$1-previous.log" 2>/dev/null ||
      rm -f "$WORK/controller-$tag-$1-previous.log"
  }
  hdr() { curl -sk -D - -o /dev/null --max-time 10 $S "$@" 2>/dev/null | tr -d '\r'; }

  # Config snapshot, taken before the checks below change annotations.
  podfile "$CPOD" /etc/nginx/nginx.conf | normalize_conf > "$WORK/nginx-$tag.conf"
  if [ ! -s "$WORK/nginx-$tag.conf" ]; then check "generated nginx.conf = snapshot" "" "could not read nginx.conf"
  elif [ "${UPDATE_SNAPSHOT:-0}" = 1 ]; then
    mkdir -p "$SNAPSHOT_DIR"; cp "$WORK/nginx-$tag.conf" "$SNAPSHOT_DIR/nginx.conf"
    check "generated nginx.conf = snapshot" ok "written $(wc -l < "$SNAPSHOT_DIR/nginx.conf") lines to smoke/snapshots/nginx.conf"
  elif [ ! -f "$SNAPSHOT_DIR/nginx.conf" ]; then
    check "generated nginx.conf = snapshot" "" "no smoke/snapshots/nginx.conf yet (UPDATE_SNAPSHOT=1)"
  elif conf_diff="$(diff -u --label snapshot --label "$tag" "$SNAPSHOT_DIR/nginx.conf" "$WORK/nginx-$tag.conf")"; then
    check "generated nginx.conf = snapshot" ok "$(wc -l < "$WORK/nginx-$tag.conf") lines"
  else
    check "generated nginx.conf = snapshot" "" "$(echo "$conf_diff" | grep -c '^[-+][^-+]') changed lines (diff below; UPDATE_SNAPSHOT=1 after review)"
  fi

  # GeoIP2 (geo-blocking in the snippets of app/app-admin): without the database the controller silently
  # disables GeoIP2 ("databases are missing"), and a snippet using $geoip2_country_code then makes the whole
  # nginx.conf invalid — every host stops reloading. So an image without the database must fail here.
  if [ "$(python3 -c "import json;c=json.load(open('$WORK/values-config.json'))['controller']['config'];print(str(c.get('use-geoip2','false')).lower())")" = true ]; then
    gl="$(k -n ingress-nginx logs "$CPOD" 2>/dev/null | grep -c 'GeoIP2 feature is enabled but the databases are missing')"
    check "GeoIP2 database loaded"          "$(grep -q 'geoip2 /etc/ingress-controller/geoip/GeoLite2-Country.mmdb' "$WORK/nginx-$tag.conf" && [ "$gl" = 0 ] && echo ok)" "geoip2 block in nginx.conf: $(grep -c 'geoip2 /etc/ingress-controller/geoip/GeoLite2-Country.mmdb' "$WORK/nginx-$tag.conf"), 'databases are missing': $gl"
    gc="$("$HERE/../geoip/check-lookup.sh" "$IMAGE" 2>&1 | tail -1)"
    check "GeoIP2 lookups in the image"     "$([ "$gc" = 'GeoIP2 lookups ok' ] && echo ok)" "$gc"
  fi
  H="$(hdr https://$HOST:$PF_HTTPS/portal/login.do)"
  st="$(echo "$H" | head -1)"
  check "app page over HTTPS"               "$(echo "$st" | has ' 200' && echo ok)" "$st"
  check "HTTP/2 to the client"              "$(echo "$st" | has '^HTTP/2' && echo ok)" "$(echo "$st" | cut -d' ' -f1)"
  # TLS 1.3 key exchange: OpenSSL >= 3.5 offers the hybrid post-quantum group X25519MLKEM768 first and nginx's
  # ssl_ecdh_curve "auto" (no ssl-ecdh-curve in the ConfigMap) keeps it — current clients negotiate it,
  # and a consumer naming it in ssl-ecdh-curve needs it in the image. Client: the image's own openssl, in the pod.
  pq="$(k -n ingress-nginx exec "$CPOD" -c controller -- sh -c "openssl s_client -connect 127.0.0.1:443 -servername $HOST -groups X25519MLKEM768 -brief </dev/null 2>&1" | sed -n 's/^Negotiated TLS1.3 group: //p')"
  check "TLS 1.3 hybrid post-quantum key exchange" "$([ "$pq" = X25519MLKEM768 ] && echo ok)" "${pq:-none} (client offers only X25519MLKEM768)"
  for h in 'referrer-policy: no-referrer' 'x-content-type-options: nosniff' 'x-xss-protection: 0' 'strict-transport-security: max-age=31536000'; do
    check "header ${h%%:*}"                 "$(echo "$H" | has -i "^$h" && echo ok)" "$(echo "$H" | grep -i "^${h%%:*}:" | head -1)"
  done
  check "backend X-XSS-Protection replaced" "$(echo "$H" | grep -ci '^x-xss-protection:' | has -x 1 && echo ok)" "$(echo "$H" | grep -ci '^x-xss-protection:') header(s)"
  js="$(echo "$H" | grep -i '^set-cookie: JSESSIONID')"
  check "JSESSIONID Secure+HttpOnly+SameSite" "$(echo "$js" | has -i 'secure' && echo "$js" | has -i 'httponly' && echo "$js" | has -i 'samesite=lax' && echo ok)" "$(echo "$js" | sed 's/JSESSIONID=[^;]*/JSESSIONID=…/')"
  ic="$(echo "$H" | grep -i '^set-cookie: INGRESSCOOKIE')"
  check "affinity cookie INGRESSCOOKIE"     "$(echo "$ic" | has -i 'secure' && echo "$ic" | has -i 'samesite=lax' && echo ok)" "$(echo "$ic" | sed 's/INGRESSCOOKIE=[^;]*/INGRESSCOOKIE=…/')"
  loc="$(hdr https://$HOST:$PF_HTTPS/portal | grep -i '^location:')"
  check "backend redirect is https://" "$(echo "$loc" | has "https://$HOST/portal/" && echo ok)" "$loc"
  r="$(hdr http://$HOST:$PF_HTTP/portal/login.do | sed -n '1p;/^location/Ip' | tr '\n' ' ')"
  check "HTTP redirects to HTTPS"           "$(echo "$r" | has -E ' 30[18] .*https://' && echo ok)" "$r"
  A="$(hdr https://$HOST:$PF_HTTPS/admin/)"
  ja="$(echo "$A" | grep -i '^set-cookie: JSESSIONID')"
  check "admin path (app-admin) + cookie flags" "$(echo "$A" | head -1 | has ' 200' && echo "$ja" | has -i httponly && echo "$ja" | has -i secure && echo ok)" "$(echo "$A" | head -1) | $(echo "$ja" | sed 's/JSESSIONID=[^;]*/JSESSIONID=…/')"
  h2c="$(curl -sk --http1.1 -o /dev/null --max-time 8 $S -H 'Connection: Upgrade, HTTP2-Settings' -H 'Upgrade: h2c' -H 'HTTP2-Settings: AAMAAABkAAQAAQAAAAIAAAAA' -w '%{http_code}' https://$HOST:$PF_HTTPS/portal/login.do)"
  check "h2c upgrade blocked"               "$([ "$h2c" = 403 ] && echo ok)" "$h2c"
  # Websocket headers towards an HTTP/2 backend: Connection and Upgrade are forbidden in HTTP/2 (RFC 9113
  # 8.2.2); nginx forwarded them and WildFly rejected the stream with a 502 (seen in production).
  # xbp patch 0003 sends neither over HTTP/2. This backend (nginx) tolerates them, so
  # the check looks at what it receives. On HTTP/1.1 the websocket pass-through must stay.
  W="$(hdr https://$HOST:$PF_HTTPS/portal/login.do --http1.1 -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==')"
  wp="$(echo "$W" | grep -i '^x-backend-protocol:' | cut -d' ' -f2)"; wc_="$(echo "$W" | grep -i '^x-backend-connection:' | cut -d' ' -f2-)"; wu="$(echo "$W" | grep -i '^x-backend-upgrade:' | cut -d' ' -f2-)"
  if [ "$wp" = HTTP/2.0 ]; then
    check "websocket headers not sent over h2c" "$(echo "$W" | head -1 | has ' 200' && [ "$wc_" = '[]' ] && [ "$wu" = '[]' ] && echo ok)" "$(echo "$W" | head -1), backend got Connection $wc_, Upgrade $wu"
  else
    check "websocket headers passed on ${wp:-?}" "$([ "$wu" = '[websocket]' ] && echo ok)" "backend got Connection $wc_, Upgrade $wu"
  fi
  # Forged client IP: with use-forwarded-headers / enable-real-ip on (trust from 0.0.0.0/0) any client can
  # set X-Forwarded-For / X-Real-IP; with both off nginx must pass only what it sees itself.
  F="$(hdr https://$HOST:$PF_HTTPS/portal/login.do -H 'X-Forwarded-For: 1.2.3.4' -H 'X-Real-IP: 1.2.3.4')"
  fx="$(echo "$F" | grep -i '^x-backend-xff:' | cut -d' ' -f2-)"; fr="$(echo "$F" | grep -i '^x-backend-real-ip:' | cut -d' ' -f2-)"
  trust="$(python3 -c "import json;c=json.load(open('$WORK/values-config.json'))['controller']['config'];print('yes' if str(c.get('use-forwarded-headers','false')).lower()=='true' or str(c.get('enable-real-ip','false')).lower()=='true' else 'no')")"
  if [ "$trust" = yes ]; then
    printf '  INFO  %-44s %s\n' "forged client IP (inputs trust headers)" "backend saw X-Forwarded-For '$fx', X-Real-IP '$fr'"
  else
    check "forged client IP ignored"            "$(echo "$fx $fr" | has '1\.2\.3\.4' || [ -z "$fx" ] || echo ok)" "backend saw X-Forwarded-For '$fx', X-Real-IP '$fr'"
  fi
  big="$(curl -sk --http1.1 -o /dev/null --max-time 6 $S -X POST -H 'Content-Length: 157286400' -H 'Expect:' -w '%{http_code}' https://$HOST:$PF_HTTPS/portal/login.do)"
  check "150 MB body rejected (100m limit)" "$([ "$big" = 413 ] && echo ok)" "$big"
  since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  x="$(curl -sk -o /dev/null --max-time 8 $S -w '%{http_code}' "https://$HOST:$PF_HTTPS/portal/?q=%3Cscript%3Ealert(1)%3C/script%3E")"
  sleep 2; mw="$(k -n ingress-nginx logs "$CPOD" --since-time="$since" 2>/dev/null | grep -c 'ModSecurity: Warning')"
  check "ModSecurity DetectionOnly (XSS)"   "$([ "$x" = 200 ] && [ "$mw" -gt 0 ] && echo ok)" "status $x, $mw warning(s)"
  # ModSecurity once per server (xbp patch 0017): a rules set belongs to one location, so the template
  # parsed the CRS once per location (seen in production: 13 copies, ~50 s per reload). When all locations
  # of a host have the same directives the server gets them once. Counted for images with the patch (its
  # comment in nginx.conf), INFO for older ones. Either way every location must run the rules: an XSS request
  # to each Ingress location of the host (both nginx forms of a Prefix path, /x/ and = /x, and /) must log a
  # ModSecurity warning for its URI.
  read -r ms_patch ms_srv ms_loc ms_all < <(python3 - "$WORK/nginx-$tag.conf" "$HOST" <<'PY'
import re, sys
conf, host = open(sys.argv[1]).read(), sys.argv[2]
crs = "modsecurity_rules_file /etc/nginx/owasp-modsecurity-crs/nginx-modsecurity.conf;"
s = conf[conf.find(f"## start server {host}\n"):conf.find(f"## end server {host}\n")]
first = re.search(r"(?m)^\s*location\s", s)
head = s[:first.start()] if first else s
print(int("xbp controller patch 0017" in s), head.count(crs), s.count(crs) - head.count(crs), conf.count(crs))
PY
)
  if [ "${ms_patch:-0}" = 1 ]; then
    check "ModSecurity once per server (0017)" "$([ "$ms_srv" = 1 ] && [ "$ms_loc" = 0 ] && echo ok)" "$HOST: CRS ${ms_srv}× in the server, ${ms_loc}× in locations; $ms_all in nginx.conf"
  else
    printf '  INFO  %-44s %s\n' "ModSecurity once per server (0017)" "image without xbp patch 0017: $HOST has the CRS in $ms_loc locations, $ms_all copies in nginx.conf"
  fi
  wpaths="$(python3 -c "import json,sys;print(' '.join(p.rstrip('/') for f in sys.argv[1:] for p in json.load(open(f))['paths']))" "$WORK/ing-app.json" "$WORK/ing-app-admin.json")"
  since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"; wuris=""
  declare -A wcode
  # A request that never reached nginx (000: the port-forward dropped it — first run 2026-11-28 missed 2 of 9
  # URIs, 90 of 90 tagged requests sent from inside the pod were logged) is sent again; the log is read until
  # every URI shows up, at most 10 s.
  for u in $(for p in $wpaths; do echo "$p/" "$p"; done) /; do
    wuris="$wuris $u"
    for _ in 1 2 3; do
      wcode[$u]="$(curl -sk -o /dev/null --max-time 8 $S -w '%{http_code}' "https://$HOST:$PF_HTTPS$u?q=%3Cscript%3Ealert(1)%3C/script%3E")"
      [ "${wcode[$u]}" != 000 ] && break; sleep 1
    done
  done
  for _ in $(seq 1 10); do
    sleep 1; wlog="$(k -n ingress-nginx logs "$CPOD" --since-time="$since" 2>/dev/null | grep 'ModSecurity: Warning')"
    wmiss=""; for u in $wuris; do echo "$wlog" | has -F "[uri \"$u\"]" || wmiss="$wmiss $u (${wcode[$u]})"; done
    [ -z "$wmiss" ] && break
  done
  echo "$wlog" > "$WORK/modsecurity-every-location.log"
  check "ModSecurity on every location (XSS)" "$([ -z "$wmiss" ] && echo ok)" "$(wc -w <<< "$wuris") URIs$([ -n "$wmiss" ] && echo ", no warning for:$wmiss")"
  # Blocking mode from a snippet (GHSA-rhq8: with configuration loaded in pieces, libmodsecurity before 3.0.19 kept
  # the first SecRuleEngine, 3.0.19 the later one). waf-on as hosts that block: the snippet includes modsecurity.conf
  # (DetectionOnly) and then sets SecRuleEngine On, the CRS file follows; an XSS request must get 403 and an ordinary
  # one 200. waf-on-first sets SecRuleEngine On before the Include, whose later DetectionOnly wins: it must stay
  # DetectionOnly (200). Both pin the semantics a libmodsecurity update could change.
  phv="$(python3 -c "import json;print(json.load(open('$WORK/ing-app.json'))['annotations'].get('nginx.ingress.kubernetes.io/proxy-http-version','1.1'))")"
  for w in on on-first; do
    if [ "$w" = on ]; then wsnip='Include /etc/nginx/modsecurity/modsecurity.conf\nSecRuleEngine On'; else wsnip='SecRuleEngine On\nInclude /etc/nginx/modsecurity/modsecurity.conf'; fi
    cat <<WAF | k apply -f - >/dev/null
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: waf-$w
  namespace: demo
  annotations:
    nginx.ingress.kubernetes.io/enable-modsecurity: "true"
    nginx.ingress.kubernetes.io/enable-owasp-core-rules: "true"
    nginx.ingress.kubernetes.io/proxy-http-version: "$phv"
    nginx.ingress.kubernetes.io/modsecurity-snippet: "$wsnip"
spec: {ingressClassName: nginx, rules: [{host: waf-$w.$HOST, http: {paths: [{path: /portal/, pathType: Prefix, backend: {service: {name: app, port: {number: 8080}}}}]}}]}
WAF
  done
  wafc() { curl -sk -o /dev/null --max-time 8 --resolve "waf-$1.$HOST:$PF_HTTPS:127.0.0.1" -w '%{http_code}' "https://waf-$1.$HOST:$PF_HTTPS/portal/$2"; }
  xss='?q=%3Cscript%3Ealert(1)%3C/script%3E'
  for _ in $(seq 1 $((60 * slow))); do [ "$(wafc on login.do)" = 200 ] && [ "$(wafc on-first login.do)" = 200 ] && break; sleep 1; done
  won="$(wafc on "$xss")"; wok="$(wafc on login.do)"; wfirst="$(wafc on-first "$xss")"
  check "ModSecurity On after the Include blocks" "$([ "$won" = 403 ] && [ "$wok" = 200 ] && echo ok)" "XSS $won, ordinary request $wok (Include modsecurity.conf, then SecRuleEngine On)"
  check "SecRuleEngine before the Include: Detection" "$([ "$wfirst" = 200 ] && echo ok)" "XSS $wfirst (SecRuleEngine On, then Include: modsecurity.conf's DetectionOnly wins)"
  k -n demo delete ingress waf-on waf-on-first --ignore-not-found >/dev/null 2>&1
  # External authentication (auth-url): an nginx 1.30.5 build passed this smoke test while every worker
  # segfaulted on auth-url requests (Lua RC modules vs nginx 1.30). Same backend Service as app, so the
  # Ingress takes app's proxy-http-version (all Ingresses of one backend alike).
  phv="$(python3 -c "import json;print(json.load(open('$WORK/ing-app.json'))['annotations'].get('nginx.ingress.kubernetes.io/proxy-http-version','1.1'))")"
  since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  cat <<AUTH | k apply -f - >/dev/null
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: smoke-auth
  namespace: demo
  annotations:
    nginx.ingress.kubernetes.io/auth-url: "http://app.demo.svc.cluster.local:8080/auth-check"
    nginx.ingress.kubernetes.io/proxy-http-version: "$phv"
spec:
  ingressClassName: nginx
  tls: [{hosts: [$HOST], secretName: demo-tls}]
  rules:
  - host: $HOST
    http: {paths: [{path: /auth-test/, pathType: Prefix, backend: {service: {name: app, port: {number: 8080}}}}]}
AUTH
  au=""; for _ in $(seq 1 $((60 * slow))); do c="$(curl -sk -o /dev/null --max-time 8 $S -H 'X-Smoke-Auth: ok' -w '%{http_code}' https://$HOST:$PF_HTTPS/auth-test/)"; [ "$c" = 200 ] && { au=1; break; }; sleep 2; done
  # The first 200 can come from a new worker while the old ones still answer with the old configuration (404):
  # nginx tells them to quit ~0.1 s after starting the new ones (kind, 1 of 7 rounds). Wait for the controller's
  # confirmation of the reload (patch 0004; since 0013 it also waits for the old workers); at most 15 s.
  for _ in $(seq 1 15); do k -n ingress-nginx logs "$CPOD" --since-time="$since" 2>/dev/null | has 'NGINX runs the new configuration' && break; sleep 1; done
  an="$(curl -sk -o /dev/null --max-time 8 $S -w '%{http_code}' https://$HOST:$PF_HTTPS/auth-test/)"
  ay="$(for _ in 1 2 3 4 5; do curl -sk -o /dev/null --max-time 8 $S -H 'X-Smoke-Auth: ok' -w '%{http_code} ' https://$HOST:$PF_HTTPS/auth-test/; done)"
  sg="$(k -n ingress-nginx logs "$CPOD" --since-time="$since" 2>/dev/null | grep -c 'exited on signal')"
  check "external auth (auth-url)"          "$([ -n "$au" ] && [ "$an" = 401 ] && [ "$ay" = '200 200 200 200 200 ' ] && [ "$sg" = 0 ] && echo ok)" "without header $an, with header $ay, worker crashes $sg"
  # Path forms against auth-url (Kong CVE-2026-125092, APISIX CVE-2026-124680: routing on one reading of the
  # path while the upstream reads another bypassed route-level authentication). nginx matches locations on the
  # normalized path and passes the request target to the upstream as the client sent it. Each target aims at
  # /auth-test/ (auth-url) from app's unprotected /portal. FAIL: the protected answer without credentials. INFO:
  # targets that reach an unprotected location while a Java servlet container's reading of the forwarded target
  # (";" path parameters dropped, %2e and %2f decoded, dot segments resolved) is /auth-test/, the "..;" exposure
  # of Tomcat-like backends, which this nginx backend cannot show itself.
  pbad=""; pjava=""; prow=""
  for t in '/portal/../auth-test/' '/portal/%2e%2e/auth-test/' '/portal/..%2fauth-test/' '/portal/..;/auth-test/' \
           '/portal;x=1/../auth-test/' '/portal/.;/../auth-test/' '/portal#/../auth-test/' '//auth-test/' '/./auth-test/' \
           '/auth-test%2f'; do
    rm -f "$WORK/pn.h" "$WORK/pn.b"
    c="$(curl -sk --max-time 8 $S --path-as-is --request-target "$t" -D "$WORK/pn.h" -o "$WORK/pn.b" -w '%{http_code}' \
      "https://$HOST:$PF_HTTPS/" 2>/dev/null || true)"
    seen="$(grep -i '^x-backend-request-uri:' "$WORK/pn.h" 2>/dev/null | head -1 | cut -d' ' -f2- | tr -d '\r')"
    grep -q authed "$WORK/pn.b" 2>/dev/null && pbad+=" $t"
    java="$(python3 -I -c '
import sys, urllib.parse
t = sys.argv[1].split("#", 1)[0].split("?", 1)[0]
p = urllib.parse.unquote("/".join(s.split(";", 1)[0] for s in t.split("/")))
out = []
for s in p.split("/"):
    if s == "..":
        out = out[:-1]
    elif s not in ("", "."):
        out.append(s)
print(("/" + "/".join(out) + ("/" if p.endswith("/") and out else "")) if t else "")' "$seen")"
    [ "$c" != 401 ] && [ "$java" = /auth-test/ ] && pjava+=" $t"
    prow+=" ${c:-000}"
  done
  check "auth-url: no path form gets past it"   "$([ -z "$pbad" ] && echo ok)" "10 targets at /auth-test/ from /portal, without credentials: statuses$prow${pbad:+; protected answer for:$pbad}"
  [ -z "$pjava" ] || printf '  INFO  %-44s %s\n' "auth-url: Java reading of forwarded targets" "would map to /auth-test/ while nginx routed them to an unprotected location:$pjava"
  k -n demo delete ingress smoke-auth --ignore-not-found >/dev/null 2>&1
  # reload: add a header via the snippet, wait for the controller to reload, see it live
  since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  snip="$(python3 -c "import json;print(json.load(open('$WORK/ing-app.json'))['annotations']['nginx.ingress.kubernetes.io/configuration-snippet'])")"
  k -n demo annotate ingress app --overwrite "nginx.ingress.kubernetes.io/configuration-snippet=${snip}more_set_headers \"X-Smoke-Reload: 1\";
" >/dev/null
  ok=""; for _ in $(seq 1 $((30 * slow))); do hdr https://$HOST:$PF_HTTPS/portal/login.do | has -i '^x-smoke-reload: 1' && { ok=ok; break; }; sleep 2; done
  check "reload after annotation change"    "$ok" "$(k -n ingress-nginx logs "$CPOD" --since-time="$since" 2>/dev/null | grep -c 'Backend successfully reloaded') successful reload(s)"
  ingress_yaml app | k apply -f - >/dev/null
  # Admission webhook incl. certgen: the patch job must have put the CA into the webhook configuration,
  # and an Ingress must pass the webhook (failurePolicy Fail: a broken webhook blocks every change).
  ca="$(k get validatingwebhookconfiguration ingress-nginx-admission -o jsonpath='{.webhooks[0].clientConfig.caBundle}' 2>/dev/null)"
  dry="$(ingress_yaml app | k apply --dry-run=server -f - 2>&1)"
  check "admission webhook answers (certgen CA)" "$([ -n "$ca" ] && echo "$dry" | has 'configured\|unchanged\|created' && echo ok)" \
    "caBundle $([ -n "$ca" ] && echo set || echo MISSING), dry-run: $(echo "$dry" | tail -1 | cut -c1-60)"
  L="$(k -n ingress-nginx logs "$CPOD" 2>/dev/null)"
  LC="$(k -n ingress-nginx logs "$CPOD" --since-time="$RUN_START" 2>/dev/null)"   # this run only (KEEP=1 clusters)
  em="$(echo "$LC" | grep -c '\[emerg\]')"; le="$(echo "$LC" | grep -cE 'runtime error|stack traceback|attempt to (index|call)')"; rf="$(echo "$LC" | grep -c 'Error reloading NGINX')"
  check "controller log clean"              "$([ "$em" = 0 ] && [ "$le" = 0 ] && [ "$rf" = 0 ] && echo ok)" "[emerg] $em, Lua errors $le, failed reloads $rf"
  # patch 0007: the first sync only after the event handlers have processed the initial objects. Only the order
  # is checked: this test creates Ingresses after the controller started, so later adds are normal here;
  # smoke/startup-race.sh reproduces the race itself (150 TLS Ingresses).
  hs="$(grep -an -m1 'Event handlers processed the initial objects' <<<"$L" | cut -d: -f1)"
  fs="$(grep -an -m1 'Configuration changes detected' <<<"$L" | cut -d: -f1)"
  check "startup: first sync after the handlers" "$([ -n "$hs" ] && [ -n "$fs" ] && [ "$hs" -lt "$fs" ] && echo ok)" \
    "$([ -n "$hs" ] && echo "handlers done (log line $hs, $(grep -a -m1 'Event handlers processed' <<<"$L" | grep -o 'waited="[^"]*"')) before the first sync (line ${fs:-none})" || echo 'no 0007 log line')"
  # Idle reloads (NGF #6379: an unstable map order rendered another nginx.conf on every sync, so every sync
  # reloaded, and every reload sent GOAWAY to HTTP/2 and gRPC clients): with nothing changing the controller
  # must not reload. Quiet first (20 s without a reload, at most 4 min, so an earlier change has gone live),
  # then 60 s with no change at all.
  for _ in $(seq 1 $((12 * slow))); do
    q0="$(date -u +%Y-%m-%dT%H:%M:%SZ)"; sleep 20
    [ "$(k -n ingress-nginx logs "$CPOD" --since-time="$q0" 2>/dev/null | grep -c 'Backend successfully reloaded')" = 0 ] && break
  done
  idle0="$(date -u +%Y-%m-%dT%H:%M:%SZ)"; sleep 60
  IL="$(k -n ingress-nginx logs "$CPOD" --since-time="$idle0" 2>/dev/null)"
  ir="$(grep -c 'Backend successfully reloaded' <<<"$IL")"; is="$(grep -c 'Configuration changes detected' <<<"$IL")"
  check "no reload while nothing changes"   "$([ "$ir" = 0 ] && echo ok)" "60 s without a change: $ir reload(s), $is sync(s) that saw changes"
  # Churn that must not reload either (NGF #6530, NIC #11695: changes to objects the configuration does not use
  # rendered a new configuration): for about 60 s a ConfigMap, a Secret and a Service no Ingress uses change every
  # 2 s, and app's endpoints change (scaled to 2 and back: endpoints reach the Lua balancer without a reload).
  # A request that fails counts, except a 502 nginx logs as "upstream sent goaway" (H2C=1): the stopping backend
  # pod closed an idle HTTP/2 connection with GOAWAY while nginx reused it, and nginx answers 502 instead of
  # retrying the request the backend never processed (nginx/nginx#1431; "invalid_header" in proxy-next-upstream
  # retries a GET, not a POST). Shown as INFO until nginx retries it.
  churn0="$(date -u +%Y-%m-%dT%H:%M:%SZ)"; churnbad=0; churn502=0; churncodes=""
  k -n demo scale deploy/app --replicas=2 >/dev/null 2>&1
  for i in $(seq 1 30); do
    k -n demo create configmap xbp-churn --from-literal=n="$i" --dry-run=client -o yaml | k apply -f - >/dev/null
    k -n demo create secret generic xbp-churn --from-literal=n="$i" --dry-run=client -o yaml | k apply -f - >/dev/null
    k -n demo create service clusterip xbp-churn --tcp="$((8000 + i)):80" --dry-run=client -o yaml | k apply -f - >/dev/null
    [ "$i" = 15 ] && k -n demo scale deploy/app --replicas=1 >/dev/null 2>&1
    code="$(curl -sk -o /dev/null --max-time 8 $S -w '%{http_code}' https://$HOST:$PF_HTTPS/portal/login.do)"
    [ "$code" = 200 ] || { churnbad=$((churnbad + 1)); churncodes="$churncodes $code (request $i)"; }
    [ "$code" = 502 ] && churn502=$((churn502 + 1))
    sleep 2
  done
  CL="$(k -n ingress-nginx logs "$CPOD" --since-time="$churn0" 2>/dev/null)"
  cr="$(grep -c 'Backend successfully reloaded' <<<"$CL")"; cs="$(grep -c 'Configuration changes detected' <<<"$CL")"
  cga502="$(grep -c 'upstream sent goaway' <<<"$CL")"; [ "$cga502" -gt "$churn502" ] && cga502="$churn502"
  check "no reload while unused objects change" "$([ "$cr" = 0 ] && [ "$((churnbad - cga502))" = 0 ] && echo ok)" \
    "30 changes each of an unused ConfigMap, Secret and Service, app scaled 1-2-1: $cr reload(s), $cs sync(s) that saw changes, requests not 200: $churnbad${churncodes:+ (${churncodes# })}"
  [ "$cga502" = 0 ] || printf '  INFO  %-44s %s\n' "backend scale-down over HTTP/2" \
    "$cga502 request(s) 502 'upstream sent goaway': the backend's GOAWAY, not retried (nginx/nginx#1431)"
  k -n demo delete configmap/xbp-churn secret/xbp-churn service/xbp-churn --ignore-not-found >/dev/null 2>&1
  k -n demo rollout status deploy/app --timeout=120s >/dev/null 2>&1
  for _ in $(seq 1 30); do [ "$(k -n demo get pods -l app=app --no-headers 2>/dev/null | wc -l)" = 1 ] && break; sleep 2; done
  # Reload race (seen in production): one kubectl call on two Ingresses = two syncs 0.1 s apart; the
  # second rewrote nginx.conf in place while the master still parsed the first ([emerg] on every pod).
  # xbp patch 0004 writes atomically and waits until the new workers run each configuration.
  since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  snip="$(python3 -c "import json;print(json.load(open('$WORK/ing-app.json'))['annotations']['nginx.ingress.kubernetes.io/configuration-snippet'])")"
  k -n demo annotate ingress app app-admin --overwrite "nginx.ingress.kubernetes.io/configuration-snippet=${snip}more_set_headers \"X-Smoke-Race: 1\";
" >/dev/null
  live=""; for _ in $(seq 1 $((60 * slow))); do hdr https://$HOST:$PF_HTTPS/portal/login.do | has -i '^x-smoke-race: 1' && hdr https://$HOST:$PF_HTTPS/admin/ | has -i '^x-smoke-race: 1' && { live=1; break; }; sleep 2; done
  sleep 5; L="$(k -n ingress-nginx logs "$CPOD" --since-time="$since" 2>/dev/null)"
  em="$(echo "$L" | grep -c '\[emerg\]')"; rf="$(echo "$L" | grep -c 'Error reloading NGINX')"; cf="$(echo "$L" | grep -c 'NGINX runs the new configuration')"
  check "two quick changes: no reload race"  "$([ -n "$live" ] && [ "$em" = 0 ] && [ "$rf" = 0 ] && echo ok)" "both live: $([ -n "$live" ] && echo yes || echo no), [emerg] $em, failed reloads $rf"
  check "reload confirmed by the new workers" "$([ "$cf" -ge 1 ] && echo ok)" "$cf confirmation(s): $(echo "$L" | grep -o 'took="[^"]*"' | tr '\n' ' ')"
  ingress_yaml app | k apply -f - >/dev/null; ingress_yaml app-admin | k apply -f - >/dev/null
  # Since patch 0004 each reload waits until the master has parsed (~10-15 s with CRS): let the restore go
  # live before the next check, or its reload queues behind these two.
  for _ in $(seq 1 $((60 * slow))); do hdr https://$HOST:$PF_HTTPS/portal/login.do | has -i '^x-smoke-race' || hdr https://$HOST:$PF_HTTPS/admin/ | has -i '^x-smoke-race' || break; sleep 2; done
  # TLS certificate rotation (as NGINX Gateway Fabric's tls_cert_rotation_test.go): a renewal writes the
  # renewed certificate into the existing Secret, and the controller hands certificates to nginx
  # through Lua (ssl_certificate_by_lua), so a renewal should go live without a reload — untested until
  # 2026-11-27. Replace the Secret's certificate and key while requests run: the new certificate must be served
  # within 60 s and no request may fail; the reloads it caused are shown (expected 0: a dynamic update).
  fpr() { openssl s_client -connect "127.0.0.1:$PF_HTTPS" -servername "$HOST" </dev/null 2>/dev/null |
    openssl x509 -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2; }
  newcert() { openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=$HOST" -addext "subjectAltName=DNS:$HOST" \
    -keyout "$WORK/$1.key" -out "$WORK/$1.crt" >/dev/null 2>&1; openssl x509 -noout -fingerprint -sha256 -in "$WORK/$1.crt" | cut -d= -f2; }
  putcert() { k -n demo create secret tls demo-tls --cert "$WORK/$1.crt" --key "$WORK/$1.key" --dry-run=client -o yaml | k apply -f - >/dev/null; }
  fp_rot="$(newcert tls-rotated)"; fp_was="$(fpr)"
  rm -f "$WORK/rot-stop"; : > "$WORK/rot-codes"
  ( while [ ! -e "$WORK/rot-stop" ]; do
      curl -sk -o /dev/null --max-time 5 $S -w '%{http_code}\n' https://$HOST:$PF_HTTPS/portal/login.do >> "$WORK/rot-codes"; sleep 0.2
    done ) & rot_probe=$!
  since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"; t0=$(date +%s)
  putcert tls-rotated
  rot_live=""; for _ in $(seq 1 $((60 * slow))); do [ "$(fpr)" = "$fp_rot" ] && { rot_live=$(( $(date +%s) - t0 )); break; }; sleep 1; done
  sleep 3; touch "$WORK/rot-stop"; wait "$rot_probe" 2>/dev/null
  rot_n="$(wc -l < "$WORK/rot-codes")"; rot_bad="$(grep -vcx 200 "$WORK/rot-codes")"
  rot_rl="$(grep -ac 'Configuration changes detected' <<<"$(k -n ingress-nginx logs "$CPOD" --since-time="$since" 2>/dev/null)")"
  check "TLS rotation: new certificate served" "$([ -n "$rot_live" ] && [ -n "$fp_was" ] && [ "$fp_was" != "$fp_rot" ] && [ "$rot_n" -gt 0 ] && [ "$rot_bad" = 0 ] && echo ok)" \
    "$([ -n "$rot_live" ] && echo "after ${rot_live} s" || echo 'NOT within 60 s'), requests $rot_n, failed $rot_bad, reloads $rot_rl"
  # A snippet that breaks nginx (duplicate proxy_redirect). Since CVE-2025-1974 the admission webhook no
  # longer runs nginx -t, so it is accepted; what matters is that nginx refuses the reload, keeps serving
  # the old config, and recovers once the ingress is removed.
  bad="$(python3 - "$HOST" <<'PYB'
import json,sys
print(json.dumps({"apiVersion":"networking.k8s.io/v1","kind":"Ingress","metadata":{"name":"smoke-bad","namespace":"demo",
 "annotations":{"nginx.ingress.kubernetes.io/configuration-snippet":"proxy_redirect off;\n"}},
 "spec":{"ingressClassName":"nginx","rules":[{"host":"bad."+sys.argv[1],"http":{"paths":[{"path":"/","pathType":"Prefix",
 "backend":{"service":{"name":"app","port":{"number":8080}}}}]}}]}}))
PYB
)"
  # Reloads are serialized since patch 0004 (~25 s each on a slow CI runner): wait until the controller is
  # idle — no new sync for 20 s — or the refusal queues behind earlier changes.
  for _ in $(seq 1 24); do
    grep -aq 'Configuration changes detected' <<<"$(k -n ingress-nginx logs "$CPOD" --since=20s 2>/dev/null)" || break; sleep 10
  done
  since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  out="$(echo "$bad" | k apply -f - 2>&1)"
  printf '  INFO  %-44s %s\n' "admission webhook on a broken snippet" "$(echo "$out" | has -i denied && echo denied || echo "accepted (expected: nginx -t deactivated for CVE-2025-1974)")"
  # up to 240 s; patch 0005 also logs "Rejected NGINX configuration kept"
  # (the log into a variable first: grep -q exits at the first match, kubectl then dies of SIGPIPE and
  # under pipefail the pipeline fails — a refusal was counted but not seen, 2026-09-28)
  refused=""; for _ in $(seq 1 $((120 * slow))); do
    grep -aqE 'Error reloading NGINX|\[emerg\]|Rejected NGINX configuration kept' <<<"$(k -n ingress-nginx logs "$CPOD" --since-time="$since" 2>/dev/null)" && { refused=1; break; }; sleep 2
  done
  BL="$(k -n ingress-nginx logs "$CPOD" --since-time="$since" 2>/dev/null)"
  during="$(curl -sk -o /dev/null --max-time 8 $S -w '%{http_code}' https://$HOST:$PF_HTTPS/portal/login.do)"
  check "broken snippet: reload refused"    "${refused:+ok}" "$( [ -n "$refused" ] && echo 'nginx rejected the new config' || echo "no reload error seen (since the change: $(grep -ac 'Configuration changes detected' <<<"$BL") syncs, $(grep -ac 'NGINX runs the new configuration' <<<"$BL") confirmed, $(grep -acE 'Error reloading|Rejected NGINX' <<<"$BL") refused)")"
  check "broken snippet: traffic unaffected" "$([ "$during" = 200 ] && echo ok)" "app $during during the failed reload"
  # patch 0006: the broken Ingress itself gets a Warning event naming the rejected line
  ev=""; for _ in $(seq 1 15); do
    ev="$(k -n demo get events --field-selector involvedObject.kind=Ingress,involvedObject.name=smoke-bad,reason=ConfigurationRejected \
      -o jsonpath='{.items[0].message}' 2>/dev/null)"; [ -n "$ev" ] && break; sleep 2
  done
  check "broken snippet: event on the Ingress" "$(grep -q 'nginx.conf line [0-9]*, in a location of this Ingress' <<<"$ev" && echo ok)" "${ev:-no ConfigurationRejected event on demo/smoke-bad}"
  # F5 NIC issue #10980 (one failing resource skips the whole reload, endpoints go stale) in ingress-nginx:
  # syncIngress returned on the refused reload before configureDynamically, so while the broken Ingress
  # stayed no endpoint change reached the Lua balancer — a backend whose pod moved (rolling update, Spot
  # reclaim) kept being sent to the old pod IP. xbp patch 0009 posts the new endpoints of the running
  # backends anyway: a counted check for images with it, INFO for older ones. Move the backend's pod, then request the app for up to 30 s; the recovery check below
  # then also needs the new endpoint to go live.
  has0009="$(k -n ingress-nginx exec "$CPOD" -- grep -q 'Endpoints updated while the configuration is refused' /nginx-ingress-controller 2>/dev/null && echo yes)"
  old_ip="$(k -n demo get pods -l app=app -o jsonpath='{.items[0].status.podIP}' 2>/dev/null)"
  k -n demo rollout restart deploy/app >/dev/null 2>&1; k -n demo rollout status deploy/app --timeout=180s >/dev/null 2>&1
  for _ in $(seq 1 30); do [ "$(k -n demo get pods -l app=app --no-headers 2>/dev/null | wc -l)" = 1 ] && break; sleep 2; done
  new_ip="$(k -n demo get pods -l app=app -o jsonpath='{.items[0].status.podIP}' 2>/dev/null)"
  moved=""; for _ in $(seq 1 15); do
    moved="$(curl -sk -o /dev/null --max-time 8 $S -w '%{http_code}' https://$HOST:$PF_HTTPS/portal/login.do)"
    [ "$moved" = 200 ] && break; sleep 2
  done
  if [ -n "$has0009" ]; then
    check "broken snippet: endpoints follow a moved pod" "$([ "$moved" = 200 ] && echo ok)" "app $moved within 30 s ($old_ip -> $new_ip)"
  else
    printf '  INFO  %-44s %s\n' "broken snippet: backend pod moved" \
      "app $moved within 30 s ($old_ip -> $new_ip; $([ "$moved" = 200 ] && echo 'endpoints updated' || echo 'endpoints frozen while reloads fail: image without patch 0009'))"
  fi
  # A certificate renewed while reloads are refused: syncIngress returns before configureDynamically, so the
  # new certificate waits like every other change (only 0009's endpoints get through). Recorded (INFO); after
  # the recovery below it must go live (counted).
  fp_frz="$(newcert tls-frozen)"; putcert tls-frozen
  frz_live=""; for _ in $(seq 1 10); do [ "$(fpr)" = "$fp_frz" ] && { frz_live=1; break; }; sleep 2; done
  k -n demo delete ingress smoke-bad --ignore-not-found >/dev/null 2>&1
  # After a refused reload nginx still runs the last good config, so removing the broken ingress needs no
  # reload. Recovery means the controller is not stuck: a new, valid change must go live again.
  snip="$(python3 -c "import json;print(json.load(open('$WORK/ing-app.json'))['annotations']['nginx.ingress.kubernetes.io/configuration-snippet'])")"
  k -n demo annotate ingress app --overwrite "nginx.ingress.kubernetes.io/configuration-snippet=${snip}more_set_headers \"X-Smoke-Recovered: 1\";
" >/dev/null
  recovered=""; for _ in $(seq 1 $((30 * slow))); do hdr https://$HOST:$PF_HTTPS/portal/login.do | has -i '^x-smoke-recovered: 1' && { recovered=1; break; }; sleep 2; done
  after="$(curl -sk -o /dev/null --max-time 8 $S -w '%{http_code}' https://$HOST:$PF_HTTPS/portal/login.do)"
  check "broken snippet: recovers after removal" "$([ -n "$recovered" ] && [ "$after" = 200 ] && echo ok)" "next valid change live: $([ -n "$recovered" ] && echo yes || echo no), app $after"
  frz_after=""; for _ in $(seq 1 $((15 * slow))); do [ "$(fpr)" = "$fp_frz" ] && { frz_after=1; break; }; sleep 2; done
  printf '  INFO  %-44s %s\n' "broken snippet: certificate renewed meanwhile" \
    "served during the refused reloads: $([ -n "$frz_live" ] && echo yes || echo 'no (waits until the recovery)')"
  check "broken snippet: renewal live after recovery" "$([ -n "$frz_after" ] && echo ok)" "the certificate renewed during the refused reloads is served: $([ -n "$frz_after" ] && echo yes || echo 'NO (lost)')"
  ingress_yaml app | k apply -f - >/dev/null
  # Proxy buffer annotations that nginx refuses, without any snippet: nginx checks the values together
  # ("proxy_busy_buffers_size" must be at least the buffer size and at most (number - 1) x size; unset, it is
  # 2 x size). proxy-buffers-number "2" with the default busy size, and a busy size of 64k next to 4 buffers of
  # 4k. Both annotations are Low risk, so allowed with snippets off. Since xbp patch 0022 the webhook refuses them
  # (counted). On an image without it the controller checks only each value's type: the webhook accepts them and
  # nginx refuses the reload; while such an Ingress stays, every other change waits. There, counted: the refusal
  # for that reason, traffic unaffected, recovery after removal; recorded: whether patch 0006's event names the
  # Ingress (it cannot, below).
  pxb=0; k -n ingress-nginx exec "$CPOD" -c controller -- grep -q InvalidProxyBuffers /nginx-ingress-controller 2>/dev/null && pxb=1
  bufing() { # name annotation value -> Ingress JSON, host NAME.$HOST
    python3 - "$HOST" "$@" <<'PYF'
import json,sys
host,name,key,val=sys.argv[1:]
print(json.dumps({"apiVersion":"networking.k8s.io/v1","kind":"Ingress","metadata":{"name":name,"namespace":"demo",
 "annotations":{"nginx.ingress.kubernetes.io/"+key:val}},
 "spec":{"ingressClassName":"nginx","rules":[{"host":name+"."+host,"http":{"paths":[{"path":"/","pathType":"Prefix",
 "backend":{"service":{"name":"app","port":{"number":8080}}}}]}}]}}))
PYF
  }
  bufn=0
  for bv in proxy-buffers-number=2 proxy-busy-buffers-size=64k; do
    bufn=$((bufn + 1)); bk="${bv%%=*}"; bval="${bv#*=}"; bname="smoke-buf-$bufn"; blabel="$bk \"$bval\""
    bm="$(bufing "$bname" "$bk" "$bval")"
    for _ in $(seq 1 24); do   # idle first, as for the broken snippet
      grep -aq 'Configuration changes detected' <<<"$(k -n ingress-nginx logs "$CPOD" --since=20s 2>/dev/null)" || break; sleep 10
    done
    since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    out="$(echo "$bm" | k apply -f - 2>&1)"
    if [ "$pxb" = 1 ]; then
      check "$blabel: webhook refuses" "$(echo "$out" | has 'denied the request.*proxy buffer annotations' && echo ok)" \
        "$(grep -o 'every new configuration: .*' <<<"$out" | cut -d' ' -f4- | cut -c1-130 | grep . || echo "accepted or refused for another reason: ${out:0:110}")"
      k -n demo delete ingress "$bname" --ignore-not-found >/dev/null 2>&1
      continue
    fi
    printf '  INFO  %-44s %s\n' "$blabel: admission webhook" "accepted"
    refused=""; for _ in $(seq 1 $((120 * slow))); do
      grep -aqE 'Error reloading NGINX|\[emerg\]|Rejected NGINX configuration kept' <<<"$(k -n ingress-nginx logs "$CPOD" --since-time="$since" 2>/dev/null)" && { refused=1; break; }; sleep 2
    done
    BL="$(k -n ingress-nginx logs "$CPOD" --since-time="$since" 2>/dev/null)"
    why="$(grep -aoE '"proxy_busy_buffers_size" must be [a-z ]+"proxy_buffers"[a-z ]*|there must be at least 2 "proxy_buffers"' <<<"$BL" | head -1)"
    check "$blabel: reload refused" "$([ -n "$refused" ] && [ -n "$why" ] && echo ok)" \
      "$([ -n "$refused" ] && echo "nginx: ${why:-refused, but not for the proxy buffers}" || echo "no reload error seen ($(grep -ac 'Configuration changes detected' <<<"$BL") syncs, $(grep -ac 'NGINX runs the new configuration' <<<"$BL") confirmed)")"
    during="$(curl -sk -o /dev/null --max-time 8 $S -w '%{http_code}' https://$HOST:$PF_HTTPS/portal/login.do)"
    check "$blabel: traffic unaffected" "$([ "$during" = 200 ] && echo ok)" "app $during during the refused reloads"
    ev=""; for _ in $(seq 1 15); do
      ev="$(k -n demo get events --field-selector involvedObject.kind=Ingress,involvedObject.name=$bname,reason=ConfigurationRejected \
        -o jsonpath='{.items[0].message}' 2>/dev/null)"; [ -n "$ev" ] && break; sleep 2
    done
    # nginx checks these values when it merges the http block and names the block's closing line, outside any
    # location: patch 0006 cannot trace that line to the Ingress
    if grep -q 'nginx.conf line [0-9]*, in a location of this Ingress' <<<"$ev"; then
      check "$blabel: event on the Ingress" ok "$ev"
    else
      printf '  INFO  %-44s %s\n' "$blabel: event on the Ingress" \
        "none: nginx names the end of the http block (line $(grep -aoE 'Rejected configuration traced to line [0-9]+' <<<"$BL" | head -1 | grep -oE '[0-9]+$' || echo '?')), outside any location"
    fi
    # a valid change while the Ingress stays: it waits (every reload is refused); it must go live after the removal
    snip="$(python3 -c "import json;print(json.load(open('$WORK/ing-app.json'))['annotations']['nginx.ingress.kubernetes.io/configuration-snippet'])")"
    k -n demo annotate ingress app --overwrite "nginx.ingress.kubernetes.io/configuration-snippet=${snip}more_set_headers \"X-Smoke-Buffers: $bufn\";
" >/dev/null
    if [ "$bufn" = 1 ]; then
      meanwhile=""; for _ in $(seq 1 10); do hdr https://$HOST:$PF_HTTPS/portal/login.do | has -i "^x-smoke-buffers: $bufn" && { meanwhile=1; break; }; sleep 2; done
      printf '  INFO  %-44s %s\n' "$blabel: other changes meanwhile" \
        "$([ -n "$meanwhile" ] && echo 'a valid change went live while it stayed' || echo 'a valid change waited 20 s: every reload refused while it stays')"
    fi
    k -n demo delete ingress "$bname" --ignore-not-found >/dev/null 2>&1
    recovered=""; for _ in $(seq 1 $((30 * slow))); do hdr https://$HOST:$PF_HTTPS/portal/login.do | has -i "^x-smoke-buffers: $bufn" && { recovered=1; break; }; sleep 2; done
    after="$(curl -sk -o /dev/null --max-time 8 $S -w '%{http_code}' https://$HOST:$PF_HTTPS/portal/login.do)"
    check "$blabel: recovers after removal" "$([ -n "$recovered" ] && [ "$after" = 200 ] && echo ok)" "the change made meanwhile live: $([ -n "$recovered" ] && echo yes || echo no), app $after"
    ingress_yaml app | k apply -f - >/dev/null
  done
  # The ConfigMap's values (xbp patch 0022). An Ingress with a busy size of 16k is valid with the ConfigMap's 8
  # buffers. Then the ConfigMap gets a number nginx refuses, 1: it is ignored with a Warning event on the
  # ConfigMap, and the default 4 makes that Ingress invalid, which has passed the webhook: it keeps its last valid
  # version, with a Warning event on it. Another change goes live meanwhile.
  if [ "$pxb" = 1 ]; then
    cmbuf() { k -n ingress-nginx patch configmap ingress-nginx-controller --type merge -p "{\"data\":{\"proxy-buffers-number\":$1}}" >/dev/null; }
    bcode() { curl -sk -o /dev/null --max-time 8 --resolve "smoke-buf-cm.$HOST:$PF_HTTPS:127.0.0.1" -w '%{http_code}' "https://smoke-buf-cm.$HOST:$PF_HTTPS/portal/login.do"; }
    cmbuf '"8"'; bcm="$(bufing smoke-buf-cm proxy-busy-buffers-size 16k)"; out=""; b8=""
    for _ in $(seq 1 30); do out="$(echo "$bcm" | k apply -f - 2>&1)" && break; sleep 1; done   # until the controller has read it
    for _ in $(seq 1 $((60 * slow))); do b8="$(bcode)"; [ "$b8" = 200 ] && break; sleep 1; done
    check "ConfigMap proxy-buffers-number \"8\": busy 16k valid" "$([ "$b8" = 200 ] && echo ok)" "$(tail -1 <<<"$out" | cut -c1-90); $b8"
    cmbuf '"1"'
    snip="$(python3 -c "import json;print(json.load(open('$WORK/ing-app.json'))['annotations']['nginx.ingress.kubernetes.io/configuration-snippet'])")"
    k -n demo annotate ingress app --overwrite "nginx.ingress.kubernetes.io/configuration-snippet=${snip}more_set_headers \"X-Smoke-Buffers: cm\";
" >/dev/null
    bl=""; for _ in $(seq 1 $((60 * slow))); do hdr https://$HOST:$PF_HTTPS/portal/login.do | has -i "^x-smoke-buffers: cm" && { bl=1; break; }; sleep 1; done
    evc=""; evi=""; for _ in $(seq 1 15); do
      evc="$(k -n ingress-nginx get events --field-selector involvedObject.kind=ConfigMap,reason=SettingIgnored -o jsonpath='{.items[0].message}' 2>/dev/null)"
      evi="$(k -n demo get events --field-selector involvedObject.name=smoke-buf-cm,reason=InvalidProxyBuffers -o jsonpath='{.items[0].message}' 2>/dev/null)"
      [ -n "$evc" ] && [ -n "$evi" ] && break; sleep 1
    done
    b1="$(bcode)"
    check "ConfigMap proxy-buffers-number \"1\": ignored" "$([ -n "$bl" ] && has '^proxy-buffers-number "1" of the ConfigMap ignored' <<<"$evc" && echo ok)" \
      "another change live: $([ -n "$bl" ] && echo yes || echo NO); event: ${evc:-none}"
    check "ConfigMap proxy-buffers-number \"1\": Ingress kept" "$([ "$b1" = 200 ] && has "still serves this Ingress's last valid version" <<<"$evi" && echo ok)" \
      "$b1; event: $(sed 's/.*every new configuration: //' <<<"${evi:-none}")"
    cmbuf null
    k -n demo delete ingress smoke-buf-cm --ignore-not-found >/dev/null 2>&1
    ingress_yaml app | k apply -f - >/dev/null
  fi
  # A failure outside every server (xbp patch 0023): a directive nginx does not know in the ConfigMap's
  # http-snippet. No Ingress is the cause, so the Warning event goes on the ConfigMap; traffic goes on, and the
  # next change goes live once the snippet is removed.
  if k -n ingress-nginx exec "$CPOD" -c controller -- grep -q 'outside every server' /nginx-ingress-controller 2>/dev/null; then
    for _ in $(seq 1 24); do   # idle first, as for the broken snippet
      grep -aq 'Configuration changes detected' <<<"$(k -n ingress-nginx logs "$CPOD" --since=20s 2>/dev/null)" || break; sleep 10
    done
    since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    k -n ingress-nginx patch configmap ingress-nginx-controller --type merge -p '{"data":{"http-snippet":"smoke_bad_directive on;"}}' >/dev/null
    ev=""; for _ in $(seq 1 $((120 * slow))); do
      ev="$(k -n ingress-nginx get events --field-selector involvedObject.kind=ConfigMap,involvedObject.name=ingress-nginx-controller,reason=ConfigurationRejected \
        -o jsonpath='{.items[0].message}' 2>/dev/null)"
      [ -n "$ev" ] && break; sleep 2
    done
    during="$(curl -sk -o /dev/null --max-time 8 $S -w '%{http_code}' https://$HOST:$PF_HTTPS/portal/login.do)"
    k -n ingress-nginx patch configmap ingress-nginx-controller --type merge -p '{"data":{"http-snippet":null}}' >/dev/null
    k -n demo annotate ingress app --overwrite "nginx.ingress.kubernetes.io/configuration-snippet=${snip}more_set_headers \"X-Smoke-Http-Snippet: recovered\";
" >/dev/null
    after=""; for _ in $(seq 1 $((60 * slow))); do hdr https://$HOST:$PF_HTTPS/portal/login.do | has -i "^x-smoke-http-snippet: recovered" && { after=1; break; }; sleep 1; done
    check "broken http-snippet: event on the ConfigMap" "$(has 'unknown directive "smoke_bad_directive" (nginx.conf line [0-9]*, in the http block' <<<"$ev" && [ "$during" = 200 ] && [ -n "$after" ] && echo ok)" \
      "app during: $during; recovered: $([ -n "$after" ] && echo yes || echo NO); event: ${ev:-none}"
    ingress_yaml app | k apply -f - >/dev/null
  fi
  # CVE-2026-116472 (fixed in the base): an Ingress whose mirror-target is the controller's own
  # /configuration endpoint. Unpatched, a client's POST with the body [] is mirrored there and replaces every
  # backend with none (503 on every host until the next sync); patched, each mirrored request carries
  # X-Ingress-Nginx-Mirror and configuration.lua refuses it (403, backends unchanged). Only for images with
  # the fix: on others the check would wipe the backends for every later step (INFO instead).
  # Same backend Service as app, so the Ingress takes app's proxy-http-version (all Ingresses of one backend alike:
  # an HTTP/1.1 Ingress next to app's h2c shares its keepalive pool and app's next request can get a 504, "no
  # connection data found for keepalive http2 connection"). The mirror subrequest itself stays HTTP/1.x.
  if [ "${MIRROR_CHECK:-auto}" = force ] ||
     k -n ingress-nginx exec "$CPOD" -- grep -q x_ingress_nginx_mirror /etc/nginx/lua/configuration.lua 2>/dev/null; then
  phv="$(python3 -c "import json;print(json.load(open('$WORK/ing-app.json'))['annotations'].get('nginx.ingress.kubernetes.io/proxy-http-version','1.1'))")"
  mir="$(python3 - "$HOST" "$phv" <<'PYM'
import json,sys
print(json.dumps({"apiVersion":"networking.k8s.io/v1","kind":"Ingress","metadata":{"name":"smoke-mirror","namespace":"demo",
 "annotations":{"nginx.ingress.kubernetes.io/mirror-target":"http://127.0.0.1:10246/configuration/backends",
                "nginx.ingress.kubernetes.io/proxy-http-version":sys.argv[2]}},
 "spec":{"ingressClassName":"nginx","rules":[{"host":"mirror."+sys.argv[1],"http":{"paths":[{"path":"/","pathType":"Prefix",
 "backend":{"service":{"name":"app","port":{"number":8080}}}}]}}]}}))
PYM
)"
  MR="--resolve mirror.$HOST:$PF_HTTPS:127.0.0.1"
  echo "$mir" | k apply -f - >/dev/null 2>&1
  mh=""; for _ in $(seq 1 $((60 * slow))); do
    mh="$(curl -sk -o /dev/null --max-time 8 $MR -w '%{http_code}' https://mirror.$HOST:$PF_HTTPS/portal/login.do)"
    [ "$mh" = 200 ] && break; sleep 2
  done
  for _ in 1 2 3; do
    curl -sk -o /dev/null --max-time 8 $MR -X POST -H 'Content-Type: application/json' --data '[]' https://mirror.$HOST:$PF_HTTPS/ || true
  done
  sleep 3   # balancer.lua picks up new backends every second
  mapp="$(curl -sk -o /dev/null --max-time 8 $S -w '%{http_code}' https://$HOST:$PF_HTTPS/portal/login.do)"
  check "mirror-target at /configuration refused" "$([ "$mh" = 200 ] && [ "$mapp" = 200 ] && echo ok)" \
    "mirror host $mh, app after 3 mirrored POSTs of [] $mapp (503: backends wiped, CVE-2026-116472)"
  k -n demo delete ingress smoke-mirror --ignore-not-found >/dev/null 2>&1
  else
    printf '  INFO  %-44s %s\n' "mirror-target at /configuration" "skipped: image without the fix (CVE-2026-116472 open)"
  fi
  # The Ingress api in namespace api (ing-api.json), an API endpoint with client certificates: its
  # server-snippet asks every client for a certificate without requiring a known CA (ssl_verify_client
  # optional_no_ca; ssl_trusted_certificate only grades it), its configuration-snippet answers 401 without a
  # certificate and 405 to anything but POST, and passes the certificate, the verification result and the DNs
  # to the backend (X-Client-* headers), which validates it. The backend here echoes those headers.
  # One change: a regex path with pathType Prefix gets ImplementationSpecific — the admission webhook refuses
  # it otherwise (strict-validate-path-type, default since controller 1.12; an Ingress created before would be
  # refused on its next update: an INFO line names it). The nginx config is the same: with
  # rewrite-target/use-regex a Prefix location is not expanded (location.go updateServerLocations).
  # Skipped when the inputs have no ing-api.json.
  if [ -s "$WORK/ing-api.json" ]; then
    k wait --for=delete namespace/api --timeout=120s >/dev/null 2>&1 || true  # previous image's
    EH="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["spec"]["rules"][0]["host"])' "$WORK/ing-api.json")"
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 2 -subj "/CN=$EH" -addext "subjectAltName=DNS:$EH" \
      -keyout "$WORK/api-tls.key" -out "$WORK/api-tls.crt" >/dev/null 2>&1
    since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    python3 - "$WORK/ing-api.json" "$BACKEND_IMAGE" "$WORK/api-tls.crt" "$WORK/api-tls.key" "$WORK/api-paths.txt" <<'PYE' | k apply -f - >/dev/null
import base64, json, re, sys
inp, img, crt, key, changed = sys.argv[1:]
d = json.load(open(inp)); spec = d["spec"]; ns = "api"
valid = re.compile(r"(?i)^/[A-Za-z0-9._\-/]*$")   # inspector/rules.go validPathType
with open(changed, "w") as out:
    for r in spec["rules"]:
        for p in r["http"]["paths"]:
            if p.get("pathType") != "ImplementationSpecific" and not valid.match(p["path"]):
                out.write("%s (%s)\n" % (p["path"], p.get("pathType"))); p["pathType"] = "ImplementationSpecific"
b64 = lambda f: base64.b64encode(open(f, "rb").read()).decode()
conf = ('server {\n  listen 8080;\n  default_type text/plain;\n  location / {\n'
        '    return 200 "uri=$request_uri\\nverify=$http_x_client_verify\\nsubject=$http_x_client_subject\\n'
        'issuer=$http_x_client_issuer\\ncert=$http_x_client_cert\\n";\n  }\n}\n')
lab = {"app": "api-echo"}
docs = [{"apiVersion": "v1", "kind": "Namespace", "metadata": {"name": ns}},
        {"apiVersion": "v1", "kind": "ConfigMap", "metadata": {"name": "api-echo", "namespace": ns}, "data": {"default.conf": conf}},
        {"apiVersion": "apps/v1", "kind": "Deployment", "metadata": {"name": "api-echo", "namespace": ns},
         "spec": {"replicas": 1, "selector": {"matchLabels": lab}, "template": {"metadata": {"labels": lab}, "spec": {
             "containers": [{"name": "nginx", "image": img, "imagePullPolicy": "IfNotPresent", "ports": [{"containerPort": 8080}],
                             "volumeMounts": [{"name": "conf", "mountPath": "/etc/nginx/conf.d"}]}],
             "volumes": [{"name": "conf", "configMap": {"name": "api-echo"}}]}}}}]
docs += [{"apiVersion": "v1", "kind": "Secret", "type": "kubernetes.io/tls", "metadata": {"name": t["secretName"], "namespace": ns},
          "data": {"tls.crt": b64(crt), "tls.key": b64(key)}} for t in spec.get("tls", [])]
ports = {}
for r in spec["rules"]:
    for p in r["http"]["paths"]:
        s = p["backend"]["service"]; port = s["port"]
        sp = {"name": port["name"], "port": 8080} if "name" in port else {"name": "p%d" % port["number"], "port": port["number"]}
        ports.setdefault(s["name"], {})[sp["name"]] = dict(sp, targetPort=8080)
docs += [{"apiVersion": "v1", "kind": "Service", "metadata": {"name": n, "namespace": ns},
          "spec": {"selector": lab, "ports": list(p.values())}} for n, p in ports.items()]
docs.append({"apiVersion": "networking.k8s.io/v1", "kind": "Ingress", "metadata": {"name": "api", "namespace": ns, "annotations": d["annotations"]},
             "spec": dict(spec, ingressClassName="nginx")})
print(json.dumps({"apiVersion": "v1", "kind": "List", "items": docs}))
PYE
    ecurl() { curl -sk --max-time 8 --resolve "$EH:$PF_HTTPS:127.0.0.1" -w '\n%{http_code} %{http_version}' "$@" "https://$EH:$PF_HTTPS/api/v1/orders"; }
    epost() { ecurl -X POST -H 'Content-Type: application/json' --data '{"item":"smoke"}' "$@"; }
    known=(--cert "$WORK/mtls-client.crt" --key "$WORK/mtls-client.key")
    # status, verify, subject, issuer, whether the certificate the backend got is the client's
    eparse() { python3 -c '
import sys, urllib.parse
body, _, last = sys.stdin.read().rpartition("\n")
f = dict(l.split("=", 1) for l in body.splitlines() if "=" in l)
cert = urllib.parse.unquote(f.get("cert", "")).strip()
same = "same" if cert and cert == open(sys.argv[1]).read().strip() else "different"
print("|".join([last.split()[0] if last else "-", f.get("verify", "-"), f.get("subject", "-"), f.get("issuer", "-"), same, last]))' "$1"; }
    [ -s "$WORK/api-paths.txt" ] && printf '  INFO  %-44s %s\n' "api endpoint: refused on its next update" \
      "webhook: $(paste -sd' ' "$WORK/api-paths.txt") — a regex needs pathType ImplementationSpecific (tested so)"
    k -n api rollout status deploy/api-echo --timeout=60s >/dev/null
    ew="timeout"; for i in $(seq 1 $((60 * slow))); do [ "$(epost "${known[@]}" | tail -1 | cut -d' ' -f1)" = 200 ] && { ew=$((i * 2)); break; }; sleep 2; done
    for _ in $(seq 1 15); do k -n ingress-nginx logs "$CPOD" --since-time="$since" 2>/dev/null | has 'NGINX runs the new configuration' && break; sleep 1; done
    none="$(epost)"; nst="$(tail -1 <<<"$none" | cut -d' ' -f1)"; get="$(ecurl "${known[@]}" | tail -1 | cut -d' ' -f1)"
    IFS='|' read -r ks kv kd ki kc kl < <(epost "${known[@]}" | eparse "$WORK/mtls-client.crt")
    k1="$(epost "${known[@]}" --http1.1 | eparse "$WORK/mtls-client.crt" | cut -d'|' -f1,2,5)"
    IFS='|' read -r us uv _ _ uc _ < <(epost --cert "$WORK/mtls-unknown.crt" --key "$WORK/mtls-unknown.key" | eparse "$WORK/mtls-unknown.crt")
    check "api endpoint: certificate required, POST only" "$([ "$nst" = 401 ] && [ "$(head -1 <<<"$none")" = 'client certificate required' ] && [ "$get" = 405 ] && echo ok)" \
      "route after ${ew}s; without a certificate $nst '$(head -1 <<<"$none")', GET $get"
    check "api endpoint: certificate to the backend" "$([ "$ks" = 200 ] && [ "$kv" = SUCCESS ] && [ "$kd" = 'CN=smoke-client,O=Smoke Client,C=DE' ] &&
      [ "$ki" = 'CN=Smoke Client CA,O=Smoke Trust' ] && [ "$kc" = same ] && [ "$k1" = '200|SUCCESS|same' ] && echo ok)" \
      "HTTP/${kl#* } $ks $kv, cert $kc, subject '$kd'; HTTP/1.1 $k1"
    check "api endpoint: unknown CA passed on" "$([ "$us" = 200 ] && [ "${uv%%:*}" = FAILED ] && [ "$uc" = same ] && echo ok)" "$us, X-Client-Verify '$uv', cert $uc"
    k delete namespace api --wait=false >/dev/null 2>&1
  else
    printf '  INFO  %-44s %s\n' "api endpoint (client certificates)" "skipped: no ing-api.json in the inputs"
  fi
  # Upstream name collision (xbp patch 0010): namespace col + Service a-web and namespace col-a +
  # Service web are both upstream "col-a-web-80". Unpatched, the second Ingress is routed to the first one's
  # Service, across namespaces (kubernetes/ingress-nginx#11938); patched, the admission webhook refuses it,
  # and if it exists anyway (here: applied with the webhook removed for a moment) it is left out with a
  # Warning event. Images without the patch get INFO lines (the exposure), unless COLLISION_CHECK=force.
  coll=0; { [ "${COLLISION_CHECK:-auto}" = force ] ||
    k -n ingress-nginx exec "$CPOD" -c controller -- grep -q UpstreamNameCollision /nginx-ingress-controller 2>/dev/null; } && coll=1
  ccheck() { if [ "$coll" = 1 ]; then check "$@"; else printf '  INFO  %-44s %s\n' "$1" "$3 (image without xbp patch 0010)"; fi; }
  k wait --for=delete namespace/col namespace/col-a --timeout=120s >/dev/null 2>&1 || true  # previous image's
  for ns in col col-a; do
    svc="web"; [ "$ns" = col ] && svc="a-web"
    python3 - "$ns" "$svc" "$BACKEND_IMAGE" <<'PYC' | k apply -f - >/dev/null
import json,sys
ns,svc,img=sys.argv[1:]
lab={"app":svc}
docs=[{"apiVersion":"v1","kind":"Namespace","metadata":{"name":ns}},
 {"apiVersion":"apps/v1","kind":"Deployment","metadata":{"name":svc,"namespace":ns},
  "spec":{"replicas":1,"selector":{"matchLabels":lab},"template":{"metadata":{"labels":lab},"spec":{"containers":[{
   "name":"nginx","image":img,"imagePullPolicy":"IfNotPresent","ports":[{"containerPort":80}],
   "command":["sh","-c","echo %s > /usr/share/nginx/html/index.html && exec nginx -g 'daemon off;'" % ns]}]}}}},
 {"apiVersion":"v1","kind":"Service","metadata":{"name":svc,"namespace":ns},"spec":{"selector":lab,"ports":[{"port":80}]}}]
print(json.dumps({"apiVersion":"v1","kind":"List","items":docs}))
PYC
  done
  colling() { # namespace service host-prefix -> Ingress JSON
    python3 -c 'import json,sys; ns,svc,h=sys.argv[1:]; print(json.dumps({"apiVersion":"networking.k8s.io/v1","kind":"Ingress",
 "metadata":{"name":"smoke-col","namespace":ns},"spec":{"ingressClassName":"nginx","rules":[{"host":h,"http":{"paths":[{"path":"/",
 "pathType":"Prefix","backend":{"service":{"name":svc,"port":{"number":80}}}}]}}]}}))' "$1" "$2" "$3.$HOST"; }
  cbody() { curl -sk --max-time 8 --resolve "$1.$HOST:$PF_HTTPS:127.0.0.1" -w ' %{http_code}' "https://$1.$HOST:$PF_HTTPS/" | tr -d '\n'; }
  k -n col rollout status deploy/a-web --timeout=60s >/dev/null; k -n col-a rollout status deploy/web --timeout=60s >/dev/null
  colling col a-web col | k apply -f - >/dev/null 2>&1
  first=""; for _ in $(seq 1 $((60 * slow))); do first="$(cbody col)"; [ "$first" = "col 200" ] && break; sleep 2; done
  denied="$(colling col-a web col-a | k apply -f - 2>&1 || true)"
  ccheck "upstream name collision: webhook refuses" "$(grep -q 'upstream name \\"col-a-web-80\\"\|upstream name "col-a-web-80"' <<<"$denied" && echo ok)" \
    "$(grep -o 'backend col-a/web:80 would get the upstream name [^;]*' <<<"$denied" | tr -d '\\' || echo "accepted; first Ingress: $first")"
  if ! k -n col-a get ingress smoke-col >/dev/null 2>&1; then  # refused: create it past the webhook
    k get validatingwebhookconfiguration ingress-nginx-admission -o json > "$WORK/vwc.json"
    k delete validatingwebhookconfiguration ingress-nginx-admission >/dev/null
    colling col-a web col-a | k apply -f - >/dev/null 2>&1
    python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); [d["metadata"].pop(f,None) for f in ("resourceVersion","uid","creationTimestamp","managedFields","generation")]; print(json.dumps(d))' "$WORK/vwc.json" | k apply -f - >/dev/null
  fi
  ev=""; second=""; for _ in $(seq 1 $((60 * slow))); do
    ev="$(k -n col-a get events --field-selector reason=UpstreamNameCollision -o jsonpath='{.items[0].message}' 2>/dev/null)"
    second="$(cbody col-a)"; { [ -n "$ev" ] || [ "$second" = "col 200" ]; } && break; sleep 2
  done
  sleep 3; second="$(cbody col-a)"; first="$(cbody col)"
  ccheck "upstream name collision: Ingress left out" "$([ "$first" = "col 200" ] && [ "${second% *}" != col ] && [ -n "$ev" ] && echo ok)" \
    "col-a host '$second' (col = the other namespace's Service), col host '$first', event: ${ev:0:50}${ev:+…}"
  k delete namespace col col-a --wait=false >/dev/null 2>&1
  # Invalid regex path (xbp patch 0016): with use-regex a path nginx's PCRE refuses made nginx refuse
  # every configuration, and the webhook accepted it — no snippet needed (kind 2026-11-26: "/zzbad(" →
  # "pcre_compile() failed: missing )"). Patched, the webhook refuses it; created past the webhook (removed for
  # a moment) it is left out with a Warning event InvalidRegexPath, and a change to app still goes live. On an
  # image without 0016 the Ingress would freeze every later step: skipped (INFO) unless REGEX_CHECK=force (the
  # negative control; the Ingress is removed again and the recovery waited for).
  rgx=0; { [ "${REGEX_CHECK:-auto}" = force ] ||
    k -n ingress-nginx exec "$CPOD" -c controller -- grep -q InvalidRegexPath /nginx-ingress-controller 2>/dev/null; } && rgx=1
  if [ "$rgx" = 1 ]; then
    phv="$(python3 -c "import json;print(json.load(open('$WORK/ing-app.json'))['annotations'].get('nginx.ingress.kubernetes.io/proxy-http-version','1.1'))")"
    rx_yaml() { cat <<RX
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: smoke-regex
  namespace: demo
  annotations:
    nginx.ingress.kubernetes.io/use-regex: "true"
    nginx.ingress.kubernetes.io/proxy-http-version: "$phv"
spec:
  ingressClassName: nginx
  rules:
  - host: regex.$HOST
    http: {paths: [{path: "/zzbad(", pathType: ImplementationSpecific, backend: {service: {name: app, port: {number: 8080}}}}]}
RX
    }
    since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    denied="$(rx_yaml | k apply -f - 2>&1 || true)"
    check "invalid regex path: webhook refuses" "$(grep -q 'is no valid regular expression' <<<"$denied" && echo ok)" \
      "$(grep -o 'path /zzbad( of host [^ ]* is no valid regular expression ([^)]*)' <<<"$denied" | head -1 || echo "accepted: $denied" | head -c 80)"
    if ! k -n demo get ingress smoke-regex >/dev/null 2>&1; then  # refused: create it past the webhook
      k get validatingwebhookconfiguration ingress-nginx-admission -o json > "$WORK/vwc.json"
      k delete validatingwebhookconfiguration ingress-nginx-admission >/dev/null
      rx_yaml | k apply -f - >/dev/null 2>&1
      python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); [d["metadata"].pop(f,None) for f in ("resourceVersion","uid","creationTimestamp","managedFields","generation")]; print(json.dumps(d))' "$WORK/vwc.json" | k apply -f - >/dev/null
    fi
    snip="$(python3 -c "import json;print(json.load(open('$WORK/ing-app.json'))['annotations']['nginx.ingress.kubernetes.io/configuration-snippet'])")"
    k -n demo annotate ingress app --overwrite "nginx.ingress.kubernetes.io/configuration-snippet=${snip}more_set_headers \"X-Smoke-Regex: 1\";
" >/dev/null
    live=""; for _ in $(seq 1 $((30 * slow))); do hdr "https://$HOST:$PF_HTTPS/portal/login.do" | has -i '^x-smoke-regex: 1' && { live=1; break; }; sleep 2; done
    ev="$(k -n demo get events --field-selector reason=InvalidRegexPath,involvedObject.name=smoke-regex -o jsonpath='{.items[0].message}' 2>/dev/null)"
    pc="$(k -n ingress-nginx logs "$CPOD" -c controller --since-time="$since" 2>/dev/null | grep -c 'pcre_compile() failed')"
    check "invalid regex path: left out, changes live" "$([ -n "$ev" ] && [ -n "$live" ] && [ "$pc" = 0 ] && echo ok)" \
      "next change on app live: ${live:-no}, pcre errors $pc, event: ${ev:0:60}${ev:+…}"
    k -n demo delete ingress smoke-regex --ignore-not-found >/dev/null 2>&1
    ingress_yaml app | k apply -f - >/dev/null
    for _ in $(seq 1 $((60 * slow))); do hdr "https://$HOST:$PF_HTTPS/portal/login.do" | has -i '^x-smoke-regex:' || break; sleep 2; done
  else
    printf '  INFO  %-44s %s\n' "invalid regex path" "skipped: image without xbp patch 0016 (such a path would freeze every reload)"
  fi
  # A named capture group in a regex path (xbp patch 0016, NGF CVE-2026-136269): nginx makes the name a
  # variable of every server, so (?<http_authorization>…) on one host emptied $http_authorization for every
  # other host, and a built-in name such as (?<host>…) makes nginx refuse every configuration. Patched, the
  # webhook refuses the Ingress; skipped (INFO) on an image whose controller lacks the check unless
  # NAMED_GROUP_CHECK=force (the negative control: the webhook accepts it, and it is removed again at once).
  if [ "${NAMED_GROUP_CHECK:-auto}" = force ] ||
      k -n ingress-nginx exec "$CPOD" -c controller -- grep -q 'has the named capture group' /nginx-ingress-controller 2>/dev/null; then
    denied="$(k apply -f - 2>&1 <<NG || true
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: smoke-named-group
  namespace: demo
  annotations:
    nginx.ingress.kubernetes.io/use-regex: "true"
spec:
  ingressClassName: nginx
  rules:
  - host: named.$HOST
    http: {paths: [{path: "/a/(?<http_authorization>[^/]*)", pathType: ImplementationSpecific, backend: {service: {name: app, port: {number: 8080}}}}]}
NG
)"
    check "regex path with a named group: webhook refuses" "$(grep -q 'has the named capture group "http_authorization"' <<<"$denied" && echo ok)" \
      "$(grep -o 'named capture group "[^"]*"' <<<"$denied" | head -1 || echo "accepted: $denied" | head -c 80)"
    k -n demo delete ingress smoke-named-group --ignore-not-found >/dev/null 2>&1
  else
    printf '  INFO  %-44s %s\n' "regex path with a named group" "skipped: the controller lacks the named-group check (xbp patch 0016)"
  fi
  # HTTP/2 and HTTP/1.1 to one backend address (two Ingresses, proxy-http-version "2" and the default): a
  # shared keep-alive pool handed an h2c connection to an HTTP/1.1 request and the reverse, which hung or
  # failed. With "keepalive … local" (xbp patch 0012) each location reuses only its own connections.
  mixsince="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  cat <<EOF | k apply -f - >/dev/null
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata: {name: mix-h2, namespace: demo, annotations: {nginx.ingress.kubernetes.io/proxy-http-version: "2"}}
spec: {ingressClassName: nginx, rules: [{host: mix-h2.$HOST, http: {paths: [{path: /portal/, pathType: Prefix, backend: {service: {name: app, port: {number: 8080}}}}]}}]}
---
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata: {name: mix-h1, namespace: demo}
spec: {ingressClassName: nginx, rules: [{host: mix-h1.$HOST, http: {paths: [{path: /portal/, pathType: Prefix, backend: {service: {name: app, port: {number: 8080}}}}]}}]}
EOF
  mixp() { curl -sk -o /dev/null --max-time 10 --resolve "mix-$1.$HOST:$PF_HTTPS:127.0.0.1" -w '%{http_code} %header{x-backend-protocol}' "https://mix-$1.$HOST:$PF_HTTPS/portal/login.do"; }
  mx=""; for _ in $(seq 1 $((60 * slow))); do [ "$(mixp h2)" = "200 HTTP/2.0" ] && [ "$(mixp h1)" = "200 HTTP/1.1" ] && { mx=1; break; }; sleep 1; done
  # One answer from each host comes from a new worker; nginx tells the old ones to quit only ~0.1 s after it
  # started the new ones, and until then they still take connections and answer the new hosts from the
  # catch-all server (404, 1 to 4 of the first requests). The controller logs a reload's end only after the
  # old workers stopped (xbp patch 0013): the 2000 requests wait until no reload is in flight.
  mixsettled=""
  if [ -n "$mx" ]; then
    for _ in $(seq 1 $((120 * slow))); do
      case "$(k -n ingress-nginx logs "$CPOD" --since-time="$mixsince" 2>/dev/null |
              grep -aE 'backend reload required|Backend successfully reloaded|Unexpected failure reloading the backend' | tail -1)" in
        *'reload required'*) sleep 0.25 ;;
        *) mixsettled=1; break ;;
      esac
    done
  fi
  if [ -n "$mx" ] && [ -n "$mixsettled" ]; then
    since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    # 2000 requests, 8 at a time, alternating: every worker's pool holds both kinds of connections
    seq 1 2000 | xargs -P 8 -I{} sh -c 'case $(( {} % 2 )) in 0) h=h2 ;; *) h=h1 ;; esac
      curl -sk -o /dev/null --max-time 10 --resolve "mix-$h.'"$HOST:$PF_HTTPS"':127.0.0.1" -w "$h %{http_code} %header{x-backend-protocol}\n" "https://mix-$h.'"$HOST:$PF_HTTPS"'/portal/login.do"' \
      > "$WORK/mix-$tag.txt"
    # A request without any answer (curl's 000: the one port-forward carries all 8 streams and drops one now
    # and then; 3 of 2000 once, the controller logging no upstream error) is asked again, alone, once. A wrong
    # answer, an error status or a crossed version is never retried, and the upstream errors count either way.
    awk '$2 != "000"' "$WORK/mix-$tag.txt" > "$WORK/mix-final-$tag.txt"
    mixretry=0
    while read -r h _; do
      mixretry=$((mixretry + 1)); echo "$h $(mixp "$h")" >> "$WORK/mix-final-$tag.txt"
    done < <(awk '$2 == "000"' "$WORK/mix-$tag.txt")
    awk '!(($1=="h2" && $2==200 && $3=="HTTP/2.0") || ($1=="h1" && $2==200 && $3=="HTTP/1.1"))' "$WORK/mix-final-$tag.txt" > "$WORK/mix-bad-$tag.txt"
    mixbad="$(wc -l < "$WORK/mix-bad-$tag.txt")"
    mixerr="$(k -n ingress-nginx logs "$CPOD" --since-time="$since" 2>/dev/null | grep -cE 'no connection data found for keepalive http2|upstream sent no valid HTTP|upstream sent too large http2 frame|upstream timed out' || true)"
    mixdetail="$mixbad of $(wc -l < "$WORK/mix-final-$tag.txt") requests failed or crossed versions ($mixretry without an answer asked again), $mixerr upstream errors"
    [ "$mixbad" = 0 ] || mixdetail="$mixdetail; $(sort "$WORK/mix-bad-$tag.txt" | uniq -c | sort -rn | head -3 | awk '{$1=$1}1' | paste -sd ';' -)"
    if grep -qE '^\s*keepalive [0-9]+ local;' "$WORK/nginx-$tag.conf"; then
      check "HTTP/2 + HTTP/1.1 Ingresses on one backend" "$([ "$mixbad" = 0 ] && [ "$mixerr" = 0 ] && echo ok)" "$mixdetail"
    else
      printf '  INFO  %-44s %s\n' "HTTP/2 + HTTP/1.1 on one backend (known bad)" "$mixdetail; the controller lacks keepalive local (xbp patch 0012)"
    fi
  elif [ -n "$mx" ]; then
    check "HTTP/2 + HTTP/1.1 Ingresses on one backend" "" "live, but the controller's reload did not end within $((30 * slow)) s"
  else
    check "HTTP/2 + HTTP/1.1 Ingresses on one backend" "" "mix-h2/mix-h1 not live: $(mixp h2) / $(mixp h1)"
  fi
  k -n demo delete ingress mix-h2 mix-h1 --ignore-not-found >/dev/null 2>&1
  # The same for TLS: an Ingress with backend-protocol HTTPS and a plain-HTTP one on the same pod:port. The backend
  # speaks only TLS (port 8443): the HTTPS Ingress must always get 200 over TLS, the plain one always the backend's
  # 400 ("plain HTTP request was sent to HTTPS port", after which the backend closes the connection). Sharing one
  # keep-alive pool per backend address, a plain request could be sent over a TLS connection the HTTPS Ingress left
  # in the pool and get 200: a crossed connection. "keepalive … local" (xbp patch 0012) keeps each location's own.
  openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=tls-app.demo.svc" -keyout "$WORK/tls-app.key" \
    -out "$WORK/tls-app.crt" >/dev/null 2>&1
  k -n demo create secret tls tls-app --cert "$WORK/tls-app.crt" --key "$WORK/tls-app.key" --dry-run=client -o yaml | k apply -f - >/dev/null
  cat <<EOF | k apply -f - >/dev/null
apiVersion: v1
kind: ConfigMap
metadata: {name: tls-app, namespace: demo}
data:
  default.conf: |
    server {
      listen 8443 ssl;
      ssl_certificate /tls/tls.crt;
      ssl_certificate_key /tls/tls.key;
      keepalive_requests 100000;
      location / { add_header X-Backend-TLS on always; return 200 "tls\n"; }
    }
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: tls-app, namespace: demo}
spec:
  replicas: 1
  selector: {matchLabels: {app: tls-app}}
  template:
    metadata: {labels: {app: tls-app}}
    spec:
      containers:
      - name: nginx
        image: $BACKEND_IMAGE
        imagePullPolicy: IfNotPresent
        ports: [{containerPort: 8443}]
        volumeMounts: [{name: conf, mountPath: /etc/nginx/conf.d}, {name: tls, mountPath: /tls}]
      volumes: [{name: conf, configMap: {name: tls-app}}, {name: tls, secret: {secretName: tls-app}}]
---
apiVersion: v1
kind: Service
metadata: {name: tls-app, namespace: demo}
spec: {selector: {app: tls-app}, ports: [{port: 8443, targetPort: 8443}]}
---
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata: {name: mixs-tls, namespace: demo, annotations: {nginx.ingress.kubernetes.io/backend-protocol: "HTTPS"}}
spec: {ingressClassName: nginx, rules: [{host: mixs-tls.$HOST, http: {paths: [{path: /, pathType: Prefix, backend: {service: {name: tls-app, port: {number: 8443}}}}]}}]}
---
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata: {name: mixs-plain, namespace: demo}
spec: {ingressClassName: nginx, rules: [{host: mixs-plain.$HOST, http: {paths: [{path: /, pathType: Prefix, backend: {service: {name: tls-app, port: {number: 8443}}}}]}}]}
EOF
  k -n demo rollout status deploy/tls-app --timeout=120s >/dev/null 2>&1
  tlsp() { curl -sk -o /dev/null --max-time 10 --resolve "mixs-$1.$HOST:$PF_HTTPS:127.0.0.1" -w '%{http_code} %header{x-backend-tls}' "https://mixs-$1.$HOST:$PF_HTTPS/"; }
  tlslive=""; for _ in $(seq 1 $((60 * slow))); do [ "$(tlsp tls)" = "200 on" ] && [ "$(tlsp plain)" = "400 " ] && { tlslive=1; break; }; sleep 1; done
  if [ -n "$tlslive" ]; then
    for _ in $(seq 1 $((120 * slow))); do   # no reload in flight (as for the h2c pair above)
      case "$(k -n ingress-nginx logs "$CPOD" --since=60s 2>/dev/null |
              grep -aE 'backend reload required|Backend successfully reloaded|Unexpected failure reloading the backend' | tail -1)" in
        *'reload required'*) sleep 0.25 ;;
        *) break ;;
      esac
    done
    # 1000 requests, 8 at a time, alternating: the TLS Ingress fills every worker's pool between plain requests
    seq 1 1000 | xargs -P 8 -I{} sh -c 'case $(( {} % 2 )) in 0) h=tls ;; *) h=plain ;; esac
      curl -sk -o /dev/null --max-time 10 --resolve "mixs-$h.'"$HOST:$PF_HTTPS"':127.0.0.1" -w "$h %{http_code} %header{x-backend-tls}\n" "https://mixs-$h.'"$HOST:$PF_HTTPS"'/"' \
      > "$WORK/mixs-$tag.txt"
    awk '$2 != "000"' "$WORK/mixs-$tag.txt" > "$WORK/mixs-final-$tag.txt"   # no answer (port-forward): asked again
    while read -r h _; do echo "$h $(tlsp "$h")" >> "$WORK/mixs-final-$tag.txt"; done < <(awk '$2 == "000"' "$WORK/mixs-$tag.txt")
    awk '!(($1=="tls" && $2==200 && $3=="on") || ($1=="plain" && $2==400 && NF==2))' "$WORK/mixs-final-$tag.txt" > "$WORK/mixs-bad-$tag.txt"
    tlsbad="$(wc -l < "$WORK/mixs-bad-$tag.txt")"; tlscrossed="$(awk '$1=="plain" && $2==200' "$WORK/mixs-bad-$tag.txt" | wc -l)"
    tlsdetail="$tlsbad of $(wc -l < "$WORK/mixs-final-$tag.txt") requests wrong, $tlscrossed plain requests answered over a TLS connection"
    [ "$tlsbad" = 0 ] || tlsdetail="$tlsdetail; $(sort "$WORK/mixs-bad-$tag.txt" | uniq -c | sort -rn | head -3 | awk '{$1=$1}1' | paste -sd ';' -)"
    if grep -qE '^\s*keepalive [0-9]+ local;' "$WORK/nginx-$tag.conf"; then
      check "HTTPS + HTTP Ingresses on one pod:port" "$([ "$tlsbad" = 0 ] && echo ok)" "$tlsdetail"
    else
      printf '  INFO  %-44s %s\n' "HTTPS + HTTP on one pod:port (known bad)" "$tlsdetail; the controller lacks keepalive local (xbp patch 0012)"
    fi
  else
    check "HTTPS + HTTP Ingresses on one pod:port" "" "mixs-tls/mixs-plain not live as expected: '$(tlsp tls)' / '$(tlsp plain)'"
  fi
  k -n demo delete ingress mixs-tls mixs-plain --ignore-not-found >/dev/null 2>&1
  k -n demo delete deploy/tls-app svc/tls-app configmap/tls-app secret/tls-app --ignore-not-found >/dev/null 2>&1
  if [ "${H2C:-0}" = 1 ]; then
    # HTTP/2 from nginx to the backend (h2c). Without "keepalive … local" (xbp patch 0012) ingress-nginx kept
    # upstream connections alive in one pool per backend address, shared by every location on it, and nginx
    # keeps HTTP/2 connection state on the connection (ngx_http_proxy_v2_module): an HTTP/1.1 connection
    # handed to an HTTP/2 request failed with "no connection data found for keepalive http2 connection", the
    # reverse with "upstream sent no valid HTTP/1.0 header", so every Ingress on the backend Service had to
    # switch together — in production switching app alone to HTTP/2 broke app-admin. Order here as in a
    # rollout: both in one call, wait until the backend really sees HTTP/2 (a reload takes ~10 s with CRS),
    # then check and load; the mixed state last.
    bproto() { hdr "https://$HOST:$PF_HTTPS$1" | grep -i '^x-backend-protocol:' | tr -d ' ' | cut -d: -f2; }
    until_proto() { # path protocol -> seconds waited, or "timeout"
      local t0; t0=$(date +%s); while [ "$(bproto "$1")" != "$2" ]; do [ $(( $(date +%s) - t0 )) -gt 90 ] && { echo timeout; return; }; sleep 1; done
      sleep 12; echo $(( $(date +%s) - t0 )); }   # +12 s: old workers (old config, own pools) drained of new requests
    load() { # requests parallel -> "total failed login-over-h2 admin-over-h2"
      seq 1 "$1" | xargs -P "$2" -I{} sh -c 'case $(( {} % 2 )) in 0) p=/portal/login.do ;; *) p=/admin/ ;; esac
        curl -sk -o /dev/null --max-time 10 --resolve '"$HOST:$PF_HTTPS"':127.0.0.1 -w "%{http_code} %header{x-backend-protocol} $p\\n" "https://'"$HOST:$PF_HTTPS"'$p"' |
        awk '{n++} $1!=200{f++} $2=="HTTP/2.0" && $3~/portal/{l++} $2=="HTTP/2.0" && $3~/admin/{a++} END{print n, f+0, l+0, a+0}'; }
    kaerr() { k -n ingress-nginx logs "$CPOD" --since-time="$1" 2>/dev/null | grep -cE 'no connection data found for keepalive http2|upstream sent no valid HTTP|upstream prematurely closed|exited on signal'; }
    since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    k -n demo annotate ingress app app-admin --overwrite nginx.ingress.kubernetes.io/proxy-http-version=2 >/dev/null 2>"$WORK/h2c-annotate.err"
    check "h2c: proxy-http-version 2 accepted (both)" "$([ -s "$WORK/h2c-annotate.err" ] || echo ok)" "$(head -c 90 "$WORK/h2c-annotate.err")"
    w1="$(until_proto /portal/login.do HTTP/2.0)"; w2="$(until_proto /admin/ HTTP/2.0)"
    check "h2c: backend receives HTTP/2 on app + app-admin" "$([ "$w1" != timeout ] && [ "$w2" != timeout ] && echo ok)" "app after ${w1} s, app-admin after ${w2} s"
    H="$(hdr https://$HOST:$PF_HTTPS/portal/login.do)"
    js="$(echo "$H" | grep -i '^set-cookie: JSESSIONID')"
    check "h2c: page 200 + JSESSIONID flags" "$(echo "$H" | head -1 | has ' 200' && echo "$js" | has -i secure && echo "$js" | has -i httponly && echo "$js" | has -i 'samesite=lax' && echo ok)" "$(echo "$H" | head -1) | $(echo "$js" | sed 's/JSESSIONID=[^;]*/JSESSIONID=…/')"
    check "h2c: backend X-XSS-Protection replaced" "$(echo "$H" | grep -i '^x-xss-protection:' | tr -d ' ' | has -ix 'x-xss-protection:0' && [ "$(echo "$H" | grep -ci '^x-xss-protection:')" = 1 ] && echo ok)" "$(echo "$H" | grep -i '^x-xss-protection:' | tr '\n' ' ')"
    loc="$(hdr https://$HOST:$PF_HTTPS/portal | grep -i '^location:')"
    check "h2c: backend redirect is https://" "$(echo "$loc" | has "https://$HOST/portal/" && echo ok)" "$loc"
    # Unknown paths go to the controller's default backend (HTTP/1.1 only) through the host's catch-all
    # location, which inherits app's annotations: without xbp patch 0002 nginx spoke HTTP/2 to it
    # ("upstream sent too large http2 frame") and answered 502 instead of 404 (seen in production).
    u="$(for _ in 1 2 3 4 5; do curl -sk -o /dev/null --max-time 8 --resolve "$HOST:$PF_HTTPS:127.0.0.1" -w '%{http_code} ' "https://$HOST:$PF_HTTPS/no-such-path"; done)"
    check "h2c: unknown path -> default backend 404" "$([ "$u" = '404 404 404 404 404 ' ] && echo ok)" "$u"
    A="$(hdr https://$HOST:$PF_HTTPS/admin/)"; ja="$(echo "$A" | grep -i '^set-cookie: JSESSIONID')"
    check "h2c: admin path + cookie flags" "$(echo "$A" | head -1 | has ' 200' && echo "$ja" | has -i httponly && echo "$ja" | has -i secure && echo ok)" "$(echo "$A" | head -1) | $(echo "$ja" | sed 's/JSESSIONID=[^;]*/JSESSIONID=…/')"
    since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"; read -r n f l a <<<"$(load 6000 8)"; e="$(kaerr "$since")"
    check "h2c: 6000 requests over app + app-admin" "$([ "$f" = 0 ] && [ "$e" = 0 ] && [ "$l" = $(( n / 2 )) ] && [ "$a" = $(( n / 2 )) ] && echo ok)" "$f of $n failed, $e pool errors, over HTTP/2: $l login + $a admin"
    L="$(k -n ingress-nginx logs "$CPOD" --since-time="$since" 2>/dev/null)"
    # Not counted: an [emerg] of the master reading nginx.conf while the controller rewrites it (reload race
    # with quick successive changes, independent of h2c — seen once).
    re='\[error\].*(upstream|http2|h2)|\[crit\]|\[alert\]|runtime error|exited on signal'
    check "h2c: no upstream/HTTP2 errors" "$([ "$(grep -cE "$re" <<<"$L")" = 0 ] && echo ok)" "$(grep -cE "$re" <<<"$L") error lines"
    # Mixed: only app-admin back on HTTP/1.1 (broken before keepalive local)
    k -n demo annotate ingress app-admin nginx.ingress.kubernetes.io/proxy-http-version- >/dev/null
    w="$(until_proto /admin/ HTTP/1.1)"
    since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"; read -r n f l a <<<"$(load 600 6)"; e="$(kaerr "$since")"
    if grep -qE '^\s*keepalive [0-9]+ local;' "$WORK/nginx-$tag.conf"; then
      check "h2c mixed (app 2, app-admin 1.1)" "$([ "$f" = 0 ] && [ "$e" = 0 ] && [ "$l" = $(( n / 2 )) ] && [ "$a" = 0 ] && echo ok)" \
        "$f of $n failed, $e pool errors, over HTTP/2: $l login + $a admin (switched after ${w} s)"
    else
      printf '  INFO  %-44s %s\n' "h2c mixed (app 2, app-admin 1.1), known bad" "$f of $n requests failed, $e pool errors (switched after ${w} s); no keepalive local"
    fi
    k -n demo annotate ingress app app-admin nginx.ingress.kubernetes.io/proxy-http-version- >/dev/null 2>&1  # apply would keep it
    until_proto /portal/login.do HTTP/1.1 >/dev/null
    ingress_yaml app | k apply -f - >/dev/null
  fi
  # Backend scale-down over HTTP/2: a stopping backend pod closes its idle HTTP/2 connections with GOAWAY, and a
  # request nginx sent on one of them at that moment, which the backend never processed, was answered 502
  # ("upstream sent goaway with error 0", nginx/nginx#1431): nginx patch 43 (nginx PR #1724) retries it. A late
  # WINDOW_UPDATE or RST_STREAM for the previous stream failed the next request on that connection ("frame for
  # unknown stream", about 0.1% of the requests here): nginx patch 44 (nginx PR #2093) ignores it. Both counted
  # from v1.15.22 on, INFO for older releases (v1.15.21's refreshes get new release numbers, not the patches). app (proxy-http-version "2" in the inputs) scales from 2 pods to 1
  # five times while two GET and two POST loops run; any other failed request counts too. Shown, not counted: POSTs
  # whose connection the stopping backend reset or closed before nginx read a GOAWAY (without non_idempotent in
  # proxy_next_upstream nginx retries no POST it has sent, over HTTP/1.1 alike). "retried silently" is a lower
  # bound for the requests retried after a GOAWAY (retried, minus error lines of retried kinds): patch 43 logs no
  # line for them.
  # The controller's log is read from the node: at this rate kubectl logs loses the rotated part.
  if [ "$(python3 -c "import json;print(json.load(open('$WORK/ing-app.json'))['annotations'].get('nginx.ingress.kubernetes.io/proxy-http-version',''))")" = 2 ]; then
    for _ in $(seq 1 24); do   # the restored app Ingress (H2C=1) live first: no sync for 20 s
      grep -aq 'Configuration changes detected' <<<"$(k -n ingress-nginx logs "$CPOD" --since=20s 2>/dev/null)" || break; sleep 10
    done
    nodelog() { docker exec "$CLUSTER-control-plane" sh -c "for f in \$(ls -tr /var/log/pods/ingress-nginx_${CPOD}_*/controller/* 2>/dev/null); do zcat -f \"\$f\"; done"; }
    sdcounts() { # goaway, unknown stream, POST reset/closed, other upstream errors, retried requests (app's host)
      nodelog | python3 -c '
import re, sys
h = sys.argv[1]; g = u = r = e = t = 0
for l in sys.stdin:
    if "upstream sent goaway" in l: g += 1
    elif "frame for unknown stream" in l: u += 1
    elif "[error]" in l and "upstream: \"" in l and "host: \"" + h in l:
        if "request: \"POST " in l and re.search(r"(reset by peer\)|prematurely closed connection) while reading response header", l): r += 1
        else: e += 1
    elif "{\"time\"" in l and "\"host\": \"" + h + "\"" in l and re.search(r"\"upstream\": \"[^\"]*, ", l): t += 1
print(g, u, r, e, t)' "$HOST"; }
    read -r sd_g0 sd_u0 sd_r0 sd_e0 sd_t0 <<<"$(sdcounts)"
    rm -f "$WORK/sd-stop"; : > "$WORK/sd-codes"
    sdload() { while [ ! -e "$WORK/sd-stop" ]; do
        curl -sk -o /dev/null --max-time 8 $S "$@" -w '%{http_code}\n' "https://$HOST:$PF_HTTPS/portal/login.do" >> "$WORK/sd-codes"
      done; }
    sdload & sd1=$!; sdload & sd2=$!; sdload -X POST --data a=b & sd3=$!; sdload -X POST --data a=b & sd4=$!
    for _ in 1 2 3 4 5; do
      k -n demo scale deploy/app --replicas=2 >/dev/null; k -n demo rollout status deploy/app --timeout=120s >/dev/null 2>&1; sleep 5
      k -n demo scale deploy/app --replicas=1 >/dev/null
      for _ in $(seq 1 30); do [ "$(k -n demo get pods -l app=app --no-headers 2>/dev/null | wc -l)" = 1 ] && break; sleep 1; done
      sleep 2
    done
    touch "$WORK/sd-stop"; wait "$sd1" "$sd2" "$sd3" "$sd4" 2>/dev/null
    sd_n="$(wc -l < "$WORK/sd-codes")"; sd_bad="$(grep -vcx 200 "$WORK/sd-codes")"; sd_502="$(grep -cx 502 "$WORK/sd-codes")"
    sd_codes="$(grep -vx 200 "$WORK/sd-codes" | sort | uniq -c | awk '{printf "%s%s×%s", (NR>1?", ":""), $1, $2}')"
    read -r sd_g sd_u sd_r sd_e sd_t <<<"$(sdcounts)"
    sd_g=$(( sd_g - sd_g0 )); sd_u=$(( sd_u - sd_u0 )); sd_r=$(( sd_r - sd_r0 )); sd_e=$(( sd_e - sd_e0 )); sd_t=$(( sd_t - sd_t0 ))
    sd_ga=$(( sd_g < sd_502 ? sd_g : sd_502 )); sd_ua=$(( sd_u < sd_502 - sd_ga ? sd_u : sd_502 - sd_ga ))
    sd_ra=$(( sd_r < sd_502 - sd_ga - sd_ua ? sd_r : sd_502 - sd_ga - sd_ua ))
    sd_other=$(( sd_bad - sd_ga - sd_ua - sd_ra ))   # failed requests no log line explains
    sd_rg=$(( sd_t > sd_e ? sd_t - sd_e : 0 ))
    sd_detail="$sd_n requests, not 200: $sd_bad${sd_codes:+ ($sd_codes)}; 'upstream sent goaway' $sd_g, retried silently $sd_rg; 'frame for unknown stream' $sd_u, POST reset $sd_r"
    sd_rel="$(sed -n 's/.*-xbp\.\([0-9][0-9]*\)$/\1/p' <<<"$tag")"
    if [ -n "$sd_rel" ] && { [ "$sd_rel" -le 25 ] || [[ "$tag" == *v1.15.21-xbp.* ]]; }; then
      printf '  INFO  %-44s %s\n' "backend scale-down over HTTP/2, known bad" "$sd_detail (release $sd_rel has no nginx patches 43 and 44)"
    else
      check "backend scale-down over HTTP/2: GOAWAY" "$([ "$sd_n" -gt 0 ] && [ "$sd_ga" = 0 ] && [ "$sd_other" = 0 ] && echo ok)" "$sd_detail"
      check "backend scale-down over HTTP/2: late frames" "$([ "$sd_n" -gt 0 ] && [ "$sd_u" = 0 ] && echo ok)" \
        "'frame for unknown stream' $sd_u in $sd_n requests"
    fi
    [ "$sd_ra" = 0 ] || printf '  INFO  %-44s %s\n' "backend scale-down over HTTP/2: POST reset" \
      "$sd_ra POST(s) 502: the stopping backend reset or closed the connection before nginx read a GOAWAY (a sent POST is not retried)"
  fi
  if [ "${RECOVERY:-1}" != 0 ]; then
    # Recovery (as NGINX Gateway Fabric's graceful_recovery_test): traffic and the same configuration must
    # come back after nginx's master dies, after the controller pod is deleted and (RECOVERY=all) after the
    # node restarts. The fork does not respawn a dead master: the controller's loop ends, /healthz fails (no
    # process for nginx.pid) and the liveness probe restarts the container (~1 min); the workers outlive
    # the master meanwhile. A change after the restart must go live with a confirmed reload (patch 0004
    # signals the master from nginx.pid, so a new master must be found).
    pf_pod() { pf_stop "$PF"; k -n ingress-nginx port-forward "pod/$CPOD" $PF_HTTPS:443 $PF_HTTP:80 >/dev/null 2>&1 & PF=$!; sleep 1; }
    routes_ok() { [ "$(curl -sk -o /dev/null --max-time 3 $S -w '%{http_code}' https://$HOST:$PF_HTTPS/portal/login.do)" = 200 ] &&
                  [ "$(curl -sk -o /dev/null --max-time 3 $S -w '%{http_code}' https://$HOST:$PF_HTTPS/admin/)" = 200 ]; }
    ready() { [ "$(k -n ingress-nginx get pod "$1" -o jsonpath='{.status.containerStatuses[0].ready}' 2>/dev/null)" = true ]; }
    restarts() { k -n ingress-nginx get pod "$CPOD" -o jsonpath='{.status.containerStatuses[0].restartCount}' 2>/dev/null; }
    conf() { podfile "$CPOD" /etc/nginx/nginx.conf 2>/dev/null | normalize_conf; }
    back() { # max seconds -> w: seconds until a ready controller pod serves app and app-admin, or "timeout"
      # (no $(...): CPOD and the port-forward's PF must reach the caller)
      local t0; t0=$(date +%s); w="timeout"
      while [ $(( $(date +%s) - t0 )) -lt "$1" ]; do
        CPOD="$(pick_pod)"
        if [ -n "$CPOD" ] && ready "$CPOD"; then
          # kill -0: the answer came through the port-forward to this pod, not one left from before
          pf_pod; for _ in 1 2 3 4 5; do routes_ok && kill -0 "$PF" 2>/dev/null && { w=$(( $(date +%s) - t0 )); return; }; sleep 1; done
        fi
        sleep 3
      done; }
    same() { if [ -n "$ref" ] && [ "$1" = "$ref" ]; then echo yes; else echo no; fi; }
    confdiff() { [ "$(same "$1")" = yes ] || diff <(echo "$ref") <(echo "$1") | head -12 | sed 's/^/    /'; }
    # The reference configuration once the collision check's hosts are gone and two readings 10 s apart
    # agree. "No sync logged for 20 s" was not enough (2026-11-26): the namespaces delete the two Ingresses
    # one after the other, and while only col-a's is left it is served (0010) — a pending sync each time.
    k wait --for=delete namespace/col namespace/col-a --timeout=$((180 * slow))s >/dev/null 2>&1 || true
    ref=""; for _ in $(seq 1 $((18 * slow))); do
      c1="$(conf)"; sleep 10; c2="$(conf)"
      if [ -n "$c1" ] && [ "$c1" = "$c2" ] && ! grep -q 'start server col' <<<"$c2"; then ref="$c2"; break; fi
    done
    [ -n "$ref" ] || printf '  INFO  %-44s %s\n' "recovery: reference configuration" "not stable within $((180 * slow)) s"
    r0="$(restarts)"; t0=$(date +%s); served=0; probes=0
    k -n ingress-nginx exec "$CPOD" -c controller -- sh -c 'kill -9 "$(cat /tmp/nginx/nginx.pid)"' >/dev/null 2>&1
    while [ "$(restarts)" = "$r0" ] && [ $(( $(date +%s) - t0 )) -lt $((180 * slow)) ]; do
      probes=$((probes + 1)); routes_ok && served=$((served + 1)); sleep 2
    done
    r1="$(restarts)"; tr=$(( $(date +%s) - t0 )); back $((180 * slow)); after="$(conf)"
    check "recovery: nginx master killed" "$([ "$r1" != "$r0" ] && [ "$w" != timeout ] && [ "$(same "$after")" = yes ] && echo ok)" \
      "container restarted after ${tr} s (restarts $r0 -> $r1), serving ${w} s later, same nginx.conf: $(same "$after"); master dead: $served of $probes probes 200"
    confdiff "$after"
    phv="$(python3 -c "import json;print(json.load(open('$WORK/ing-app.json'))['annotations'].get('nginx.ingress.kubernetes.io/proxy-http-version','1.1'))")"
    since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    python3 - "$HOST" "$phv" <<'PYR' | k apply -f - >/dev/null 2>&1
import json,sys
print(json.dumps({"apiVersion":"networking.k8s.io/v1","kind":"Ingress","metadata":{"name":"smoke-rec","namespace":"demo",
 "annotations":{"nginx.ingress.kubernetes.io/proxy-http-version":sys.argv[2]}},
 "spec":{"ingressClassName":"nginx","rules":[{"host":"rec."+sys.argv[1],"http":{"paths":[{"path":"/","pathType":"Prefix",
 "backend":{"service":{"name":"app","port":{"number":8080}}}}]}}]}}))
PYR
    rc=""; for _ in $(seq 1 $((60 * slow))); do
      rc="$(curl -sk -o /dev/null --max-time 5 --resolve "rec.$HOST:$PF_HTTPS:127.0.0.1" -w '%{http_code}' "https://rec.$HOST:$PF_HTTPS/portal/login.do")"
      [ "$rc" = 200 ] && break; sleep 2
    done
    # the first 200 can come from a new worker before the controller logs its confirmation (kind: 0.3-0.5 s):
    # wait for the line, at most 15 s
    for _ in $(seq 1 15); do
      cf="$(grep -ac 'NGINX runs the new configuration' <<<"$(k -n ingress-nginx logs "$CPOD" -c controller --since-time="$since" 2>/dev/null)")"
      [ "${cf:-0}" -ge 1 ] && break; sleep 1
    done
    check "recovery: change after the restart goes live" "$([ "$rc" = 200 ] && [ "${cf:-0}" -ge 1 ] && echo ok)" "new host $rc, reload confirmations $cf"
    k -n demo delete ingress smoke-rec >/dev/null 2>&1
    keep_logs before-pod-deleted   # the pod's log goes with it
    old="$CPOD"; k -n ingress-nginx delete pod "$old" --wait=false >/dev/null
    back $((240 * slow)); after="$(conf)"
    check "recovery: controller pod deleted" "$([ "$w" != timeout ] && [ "$CPOD" != "$old" ] && [ "$(same "$after")" = yes ] && echo ok)" \
      "new pod $CPOD serving after ${w} s, same nginx.conf: $(same "$after")"
    confdiff "$after"
    if [ "${RECOVERY:-1}" = all ]; then
      t0=$(date +%s); docker restart "$CLUSTER-control-plane" >/dev/null
      for _ in $(seq 1 $((90 * slow))); do k get --raw /readyz >/dev/null 2>&1 && break; sleep 2; done
      back $((300 * slow)); after="$(conf)"
      check "recovery: kind node restarted" "$([ "$w" != timeout ] && [ "$(same "$after")" = yes ] && echo ok)" \
        "serving after ${w} s ($(( $(date +%s) - t0 )) s since the restart), same nginx.conf: $(same "$after")"
      confdiff "$after"
    fi
  fi
  pf_stop "$PF"
  if [ "$fail" != 0 ] && [ -n "${DIAG_DIR:-}" ]; then
    D="$DIAG_DIR/$tag"; mkdir -p "$D"
    keep_logs end
    find "$WORK" -maxdepth 1 -type f -name "*-$tag*" ! -name '*.key' ! -name '*.pem' -exec cp {} "$D/" \;   # failed checks, logs, request lists
    k -n ingress-nginx exec "$CPOD" -c controller -- cat /etc/nginx/nginx.conf > "$D/nginx.conf" 2>&1 || true
    k get ingress -A -o yaml > "$D/ingresses.yaml" 2>&1 || true
    { k get pods -A -o wide; echo; k -n ingress-nginx describe pods; } > "$D/pods.txt" 2>&1 || true
    k get events -A --sort-by=.lastTimestamp > "$D/events.txt" 2>&1 || true
    echo "  evidence of the failed checks: $D ($(find "$D" -type f | wc -l) files)"
  fi
  [ -z "$conf_diff" ] || { echo "  nginx.conf diff (snapshot → $tag):"; echo "$conf_diff" | sed 's/^/    /'; }
  echo "  result for $tag: $pass passed, $fail failed"
  [ "$fail" = 0 ] || OVERALL=1
done

if [ "${KEEP:-0}" != 1 ]; then step "delete cluster"; "$KIND" delete cluster --name "$CLUSTER" --kubeconfig "$KCFG" >/dev/null; fi
[ "$(kubectl config current-context 2>/dev/null || true)" = "$USER_CTX" ] && echo "kubectl context unchanged${USER_CTX:+: $USER_CTX}"
exit $OVERALL
exit
}
