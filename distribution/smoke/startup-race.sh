#!/usr/bin/env bash
# Start-up race check (xbp patch 0007: the initial sync waits for every event handler) in a kind cluster
# kept by the smoke test:
#
#   KEEP=1 smoke/kind-smoke.sh IMAGE && smoke/startup-race.sh IMAGE [RUNS]
#
# Creates 150 Ingresses with their own TLS secrets (once; the handler's secret sync is what makes it slow
# enough), limits the controller to 800m CPU, switches it to IMAGE, restarts it RUNS times [5] and reports
# per start: Ingress adds logged after the first sync began ("late": the first configuration was built from
# a partial store), reloads, and 0007's log line. Delete the cluster afterwards (smoke/bin/kind delete
# cluster --name ingress-smoke).
{
set -uo pipefail
IMAGE="$1"; RUNS="${2:-5}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export KUBECONFIG=$HERE/kubeconfig
k() { kubectl "$@"; }
if ! k -n demo get ingress race-149 >/dev/null 2>&1; then
  # one self-signed certificate for all 150 secrets (*.example.test)
  T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
  openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=*.example.test" -addext "subjectAltName=DNS:*.example.test" \
    -keyout "$T/tls.key" -out "$T/tls.crt" >/dev/null 2>&1 || { echo "openssl failed" >&2; exit 1; }
  C="$(base64 -w0 < "$T/tls.crt")"; K="$(base64 -w0 < "$T/tls.key")"
  for i in $(seq 0 149); do cat <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: race-tls-$i
  namespace: demo
type: kubernetes.io/tls
data:
  tls.crt: $C
  tls.key: $K
---
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: race-$i
  namespace: demo
  annotations:
    nginx.ingress.kubernetes.io/configuration-snippet: |
      more_set_headers "X-Race: $i";
    nginx.ingress.kubernetes.io/limit-rps: "20"
    nginx.ingress.kubernetes.io/proxy-body-size: 10m
spec:
  ingressClassName: nginx
  tls:
  - hosts: [race-$i.example.test]
    secretName: race-tls-$i
  rules:
  - host: race-$i.example.test
    http:
      paths:
      - path: /
        pathType: Prefix
        backend:
          service:
            name: app
            port:
              number: 8080
---
EOF
  done | k apply -f - >/dev/null
  echo "150 Ingresses created"; sleep 30
fi
k -n ingress-nginx set resources deploy/ingress-nginx-controller -c controller --limits=cpu=800m >/dev/null
"${KIND:-$HERE/bin/kind}" load docker-image --name ingress-smoke "$IMAGE" >/dev/null
k -n ingress-nginx set image deploy/ingress-nginx-controller controller="$IMAGE" >/dev/null
k -n ingress-nginx rollout status deploy/ingress-nginx-controller --timeout=300s >/dev/null
for r in $(seq 1 "$RUNS"); do
  old="$(k -n ingress-nginx get pods -l app.kubernetes.io/component=controller -o name)"
  k -n ingress-nginx delete $old --wait=false >/dev/null
  for _ in $(seq 1 90); do
    p="$(k -n ingress-nginx get pods -l app.kubernetes.io/component=controller --field-selector=status.phase=Running -o name | grep -v "$old" | head -1)"
    [ -n "$p" ] && [ "$(k -n ingress-nginx get $p -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" = True ] && break
    sleep 2
  done
  sleep 20
  L="$(k -n ingress-nginx logs $p -c controller 2>/dev/null | grep -av '^{')"
  t1="$(grep -a -m1 'Configuration changes detected' <<<"$L" | awk '{print $2}')"
  late="$(grep -a 'Found valid IngressClass' <<<"$L" | awk -v t="$t1" '$2 > t' | wc -l)"
  total="$(grep -ac 'Found valid IngressClass' <<<"$L")"
  reloads="$(grep -ac 'NGINX runs the new configuration' <<<"$L")"
  h="$(grep -a 'Event handlers processed' <<<"$L" | grep -o 'waited="[^"]*"')"
  echo "run $r: $p first sync $t1, Ingress adds after it: $late of $total, reloads: $reloads ${h:+(0007 $h)}"
done
exit
}
