#!/usr/bin/env bash
# Check the GeoIP2 country database inside a controller image with the image's own nginx and
# ngx_http_geoip2_module (the lookup the controller's template configures: country iso_code).
#
#   distribution/geoip/check-lookup.sh IMAGE
#   DOCKER_PLATFORM=linux/arm64 distribution/geoip/check-lookup.sh IMAGE   an image of another architecture (QEMU)
#
# Starts nginx in the image with a small test config (no network needed) and looks up a few addresses
# whose country is stable; a private address must have no country (the rule must exempt it).
{  # parsed as a whole before it runs: bash reads a script while executing it, and editing a running
   # script made it execute shifted code
set -euo pipefail
IMAGE="${1:?usage: distribution/geoip/check-lookup.sh IMAGE}"
DB=/etc/ingress-controller/geoip/GeoLite2-Country.mmdb
# address expected-country (- = none)
CASES='8.8.8.8 US
217.0.0.1 DE
212.58.244.1 GB
109.92.0.1 RS
2a00:1450:4001::1 DE
10.0.0.1 -'
script=$(cat <<EOF
set -e
test -r $DB || { echo "$DB missing"; exit 1; }
cat > /tmp/geo.conf <<'CONF'
load_module /etc/nginx/modules/ngx_http_geoip2_module.so;
pid /tmp/geo.pid;
error_log /dev/stderr warn;
events {}
http {
  access_log off;
  client_body_temp_path /tmp; proxy_temp_path /tmp; fastcgi_temp_path /tmp;
  geoip2 $DB {
    \$geoip2_country_code source=\$arg_ip country iso_code;
  }
  server { listen 127.0.0.1:18081; location / { return 200 "[\$geoip2_country_code]"; } }
}
CONF
nginx -c /tmp/geo.conf
echo "\$CASES" | while read -r ip want; do
  got=\$(curl -s --max-time 5 "http://127.0.0.1:18081/?ip=\$ip" | tr -d '[]')
  [ -n "\$got" ] || got=-
  if [ "\$got" = "\$want" ]; then echo "  ok   \$ip -> \$got"; else echo "  FAIL \$ip -> \$got (expected \$want)"; fi
done
nginx -c /tmp/geo.conf -s quit 2>/dev/null
EOF
)
out="$(docker run --rm ${DOCKER_PLATFORM:+--platform "$DOCKER_PLATFORM"} -e CASES="$CASES" --entrypoint sh "$IMAGE" -c "$script" 2>&1)" || { echo "$out"; echo "ERROR: GeoIP2 check could not run in $IMAGE" >&2; exit 1; }
echo "$out"
if grep -q FAIL <<<"$out"; then echo "ERROR: GeoIP2 lookups wrong in $IMAGE" >&2; exit 1; fi
echo "GeoIP2 lookups ok"
exit
}
