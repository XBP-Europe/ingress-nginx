# Smoke test inputs (synthetic)

Made-up inputs for `../kind-smoke.sh`: hosts under `example.test`, documentation address ranges
(192.0.2.0/24, 198.51.100.0/24, 203.0.113.0/24) and invented paths and rule IDs. They exercise the
features a typical production setup uses, so the smoke test and the rendered `../snapshots/nginx.conf`
cover them:

- `values-config.json`: Helm values with the controller ConfigMap (`controller.config`: GeoIP2, a JSON
  access log, header buffer sizes, timeouts, no trust in forwarded headers, snippets allowed at the
  `Critical` risk level) and the GeoIP2 database flag (`controller.extraArgs`).
- `ing-app.json`, `ing-app-admin.json`: annotations and paths of two Ingresses on one host
  (`app.example.test`, namespace `demo`, one backend Service): geo-blocking by country with
  `$geoip2_country_code` and address allowlists, security headers, h2c upgrades refused, ModSecurity with
  the OWASP CRS and path exclusions, rate and connection limits, cookie affinity, a 100m body limit and
  HTTP/2 (h2c) to the backend.
- `ing-api.json`: a whole Ingress (`api.example.test`, namespace `api`): regex paths with
  `rewrite-target`, client certificates requested but not required (`ssl_verify_client optional_no_ca`
  in a server-snippet) and passed to the backend, POST only, ModSecurity, strict timeouts and body size.

Another set of inputs (e.g. taken from your own cluster) goes in with `INPUTS=DIR`; `ing-api.json` is
optional.
