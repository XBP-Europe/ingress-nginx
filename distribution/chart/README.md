# Helm chart: `charts/ingress-nginx` + this overlay

[`build-chart.sh`](build-chart.sh) builds the chart of an exact commit from three parts:

1. `charts/ingress-nginx` of that commit (`git archive`) — templates, helpers and defaults unchanged;
2. this overlay of the same commit: [`values.yaml`](values.yaml) deep-merged into the chart's `values.yaml`
   (maps merge, lists and scalars replace; the digest-pinned `yq` of `lint.sh`) and
   [`templates/`](templates/) added;
3. with `--tag …`: the controller image (registry, image, tag, **digest**) set as the default, as a
   release does.

The chart name, value structure and resource names are the upstream chart's: existing installations keep
their values files and upgrade in place. The overlay hash (over `values.yaml` and `templates/`) is the
Chart.yaml annotation `xbp-europe/overlay`.

## What the overlay sets

Product defaults, right for these images in any cluster; an environment may override each:

| Key | Value | Why |
|---|---|---|
| `controller.lifecycle.preStop`, `terminationGracePeriodSeconds` | `sleep 30; /wait-shutdown`, 300 s | the load balancer needs time to stop sending new connections |
| `controller.maxUnavailable`, `unhealthyPodEvictionPolicy` | 1, `AlwaysAllow` | the PDB (with more than one replica); a stuck pod cannot block a drain |
| `controller.priorityClassName` + `xbp.priorityClass` | `ingress-nginx-controller` (1e8, `preemptionPolicy: Never`) | first in the scheduling queue after a node loss, never evicts other pods; `templates/priorityclass.yaml` creates it |
| `controller.config.use-forwarded-headers`, `enable-real-ip` | `"false"` | clients cannot set their own IP |
| `controller.config.use-geoip2`, `controller.extraArgs.maxmind-edition-ids` | `"true"`, `GeoLite2-Country` | the DB-IP database every image carries, no MaxMind download |
| `controller.config.error-log-level` | `info` | ModSecurity logs its findings at `[info]` |
| `controller.config.annotation-value-word-blocklist` | `load_module,lua_package,_by_lua,serviceaccount,/var/run/secrets` | the admission webhook refuses an annotation value with one of these words (module or Lua loading, the service account token); narrow, so ordinary snippets pass |
| `controller.startupProbe` | `/healthz`, 5 s delay, 30 × 10 s | the chart's liveness probe killed starts still loading the first configuration with the CRS |
| `controller.admissionWebhooks` | on, `failurePolicy: Fail` | validates annotations |
| `controller.metrics.enabled`, `prometheusRule.rules` | on, 6 alert rules (tested by `test-rules.sh`) | the rules deploy when an environment enables `prometheusRule` (needs the Prometheus operator's CRDs) |
| `controller.enableMimalloc` | `true` | as upstream |

Not here (environment-specific): the Service (type, IP, `externalTrafficPolicy`, cloud annotations),
replicas, resources, node/zone spread, init containers and volumes, the log format and other ConfigMap keys,
ServiceMonitor/PrometheusRule enablement and their labels.

## Build, test, change

```sh
distribution/chart/build-chart.sh --out distribution/work/chart            # HEAD, no image default
helm template ingress-nginx distribution/work/chart/ingress-nginx -n ingress-nginx -f my-values.yaml
```

- The chart is built from a commit: commit an overlay change before building it.
- The smoke test (`distribution/smoke/kind-smoke.sh`) builds this chart itself (unless `CHART` is given) and
  installs it in kind, so the overlay's defaults are tested with every image.
- The PriorityClass carries `helm.sh/resource-policy: keep`: Helm never deletes it — not on a rollback to a
  chart without it (pods referencing a missing class would be rejected at admission), not on uninstall.
- A PriorityClass that already exists outside Helm must carry Helm's ownership before the first upgrade
  with this chart: label `app.kubernetes.io/managed-by=Helm`, annotations `meta.helm.sh/release-name`
  and `meta.helm.sh/release-namespace`.
