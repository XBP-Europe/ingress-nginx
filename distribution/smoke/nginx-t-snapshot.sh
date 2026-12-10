#!/usr/bin/env bash
# nginx -t on the committed nginx.conf snapshot inside a controller image — no cluster (as Kong checks its
# golden outputs against a real Kong). Catches an image whose nginx, modules, Lua files, ModSecurity/CRS or
# GeoIP database no longer accept the configuration the smoke test's inputs render (GeoIP2, snippets,
# ModSecurity with the CRS, client certificates), in seconds instead of a kind run.
#
#   smoke/nginx-t-snapshot.sh IMAGE [SNAPSHOT]      SNAPSHOT default smoke/snapshots/nginx.conf
#   DOCKER_PLATFORM=linux/arm64 smoke/nginx-t-snapshot.sh IMAGE   an image of another architecture (QEMU)
#
# The snapshot is normalized (smoke/kind-smoke.sh normalize_conf); the placeholders get valid values back,
# and the files the controller writes at runtime are generated (its default fake certificate, and the TLS
# credentials of the dynamic configuration's sockets in /tmp/nginx/configuration: a throwaway self-signed
# certificate as server certificate and client CA, which is all nginx -t loads). Limits:
# nginx -t does not run Lua and does not bind the listen ports; the snapshot is what the *current* template
# renders — a template change shows up in the kind smoke test, not here.
{  # parsed as a whole before it runs: bash reads a script while executing it, and editing a running
   # script made it execute shifted code
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IMAGE="${1:?usage: smoke/nginx-t-snapshot.sh IMAGE [SNAPSHOT]}"
SNAPSHOT="${2:-$HERE/snapshots/nginx.conf}"
# outside /tmp: a snap-packaged Docker cannot mount it
T="$HERE/work/nginx-t"; rm -rf "$T"; mkdir -p "$T"
sed -E -e 's/<cpus>/2/; s/<affinity>/auto/; s/<nofile>/65535/; s/<connections>/16384/' \
  -e 's/<cluster-dns>/127.0.0.1/g; s/<generation>/1/' \
  -e 's/<uid>/00000000-0000-0000-0000-000000000000/g' \
  -e 's/\$(allowlist|limit)_<b64-uid>/$\1_AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA/g' "$SNAPSHOT" > "$T/nginx.conf"
left="$(grep -oE '<(cpus|affinity|nofile|connections|cluster-dns|generation|uid|b64-uid)>' "$T/nginx.conf" | sort -u | tr '\n' ' ' || true)"
[ -z "$left" ] || { echo "ERROR: placeholders left in the snapshot: $left" >&2; exit 1; }
chmod -R a+rwX "$T"
out="$(docker run --rm ${DOCKER_PLATFORM:+--platform "$DOCKER_PLATFORM"} --entrypoint sh -v "$T:/check" "$IMAGE" -c '
  set -e
  mkdir -p /tmp/nginx
  openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=Kubernetes Ingress Controller Fake Certificate" \
    -keyout /tmp/k.pem -out /tmp/c.pem 2>/dev/null
  cat /tmp/c.pem /tmp/k.pem > /etc/ingress-controller/ssl/default-fake-certificate.pem
  mkdir -p -m 0700 /tmp/nginx/configuration
  openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=localhost" \
    -keyout /tmp/nginx/configuration/server.key -out /tmp/nginx/configuration/server.crt 2>/dev/null
  cp /tmp/nginx/configuration/server.crt /tmp/nginx/configuration/ca.crt
  nginx -t -c /check/nginx.conf 2>&1' 2>&1)" && rc=0 || rc=$?
echo "$out" | grep -vE '^\s*$' | sed 's/^/  /'
if [ "$rc" != 0 ] || ! grep -q 'test is successful' <<<"$out"; then
  echo "ERROR: nginx -t rejects the snapshot in $IMAGE" >&2; exit 1
fi
echo "nginx -t accepts the snapshot ($(wc -l < "$SNAPSHOT") lines) in $IMAGE"
exit
}
