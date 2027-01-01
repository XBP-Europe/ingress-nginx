# XBP Europe ingress-nginx distribution

A maintained build of the ingress-nginx controller for Kubernetes, kept by XBP Europe: current nginx,
libmodsecurity and OWASP CRS releases, and fixes from running it in production.

> [!IMPORTANT]
> The Kubernetes project [retired ingress-nginx](https://kubernetes.io/blog/2025/11/11/ingress-nginx-retirement/)
> in March 2026, and [`kubernetes/ingress-nginx`](https://github.com/kubernetes/ingress-nginx) is archived. This
> repository is based on [`chainguard-forks/ingress-nginx`](https://github.com/chainguard-forks/ingress-nginx)
> `controller-v1.15.22`, which is based on `kubernetes/ingress-nginx`. It is not affiliated with the
> Kubernetes project, the CNCF, F5 or Chainguard.
>
> If you do not run ingress-nginx yet, look at a [Gateway API](https://gateway-api.sigs.k8s.io/)
> implementation instead.

## Benefits

- **A drop-in replacement for the retired controller:** the chart keeps the upstream chart's name, value
  structure and resource names, so an existing installation keeps its values file and upgrades in place
  ([`distribution/chart/`](distribution/chart/README.md), with how to switch from the upstream chart). Images for linux/amd64 and linux/arm64, both built
  and checked on native runners.
- **Current components, security fixes as they come out:** nginx 1.31.11 (mainline) with OpenResty's Lua
  modules and nginx patch set, libmodsecurity 3.0.19 with ModSecurity-nginx 1.0.6, OWASP CRS 4.32.0, Go 1.27.5
  and Alpine 3.25.1 ([`build.sh`](images/nginx/rootfs/build.sh), [`patches/`](images/nginx/rootfs/patches/)).
  Security releases of nginx, ModSecurity and the CRS are released through the full gate as soon as they are
  out: CRS 4.32.0, with fixes for 10 advisories, was in a release on the day it was published.
- **Verifiable releases:** keyless Sigstore signatures, SLSA provenance from an isolated workflow, GitHub
  artifact attestations, an SBOM and an OpenVEX document per release, on releases that cannot be changed
  afterwards; [VERIFY.md](VERIFY.md) shows how to check each, with tested Kyverno and policy-controller policies.
  The image a release publishes is the one its gates tested; it is never rebuilt.
- **Tested below the controller:** nginx's own test suite under AddressSanitizer and UndefinedBehaviorSanitizer
  ([`images/nginx/tests/`](images/nginx/tests/)), the OpenResty Lua modules' own tests
  ([`images/nginx/tests-lua/`](images/nginx/tests-lua/)) and ModSecurity's, with libmodsecurity's, under the
  sanitizers, OWASP CRS's regression suite of 5,538 tests ([`distribution/crs-tests/`](distribution/crs-tests/)),
  and Go fuzzing of the annotation validators.
- **Tested as it is deployed:** the full e2e suite, a smoke test in kind on Kubernetes 1.34 to 1.37, Helm
  upgrades from the previous release and from the last kubernetes/ingress-nginx chart (4.15.1, prepared as
  [the chart's notes](distribution/chart/README.md#switching-from-the-kubernetesingress-nginx-chart) say) under
  HTTP/1.1, HTTP/2 and WebSocket traffic in which no request may fail
  ([`upgrade-under-traffic.sh`](distribution/smoke/upgrade-under-traffic.sh)), the chart installed from the
  release's own digests, and a weekly performance comparison with the latest release
  ([`distribution/perf/`](distribution/perf/)).
- **Watched daily:** a vulnerability check of the sources and of every platform of the published images,
  including what an image scanner cannot see in the nginx and ModSecurity code built from source
  ([`cve-check.yml`](.github/workflows/cve-check.yml)); a weekly OS and GeoIP refresh, released through the same
  gate ([`os-refresh.yml`](.github/workflows/os-refresh.yml)).
- **Release notes you can act on:** every release lists the versions it contains, every change since the previous
  release, an upgrade note for each change that needs one, the security fixes it brings (also as OpenVEX) and
  the known issues on each architecture, such as a fix Alpine has not published yet.
- **Safer chart defaults:** a PodDisruptionBudget and a PriorityClass for the controller, time for the load
  balancer to stop sending connections before a pod exits, a startup probe that allows for loading the CRS,
  client IP headers not trusted, annotation values that load modules or Lua or read service account tokens
  refused by the admission webhook, and six Prometheus alert rules tested with promtool (listed under
  [What is different from the base](#what-is-different-from-the-base)).
- **Fixes from running it in production:** reloads confirmed by nginx, a rejected configuration reported as an
  event on the Ingress that caused it, HTTP/2 (h2c) backends that can share an address with HTTP/1.1 ones, regex
  paths validated before nginx sees them, the dynamic configuration over authenticated Unix sockets, and more:
  one commit each, listed in [What is different from the base](#what-is-different-from-the-base).

## Releases

Every release is built by [`release.yml`](.github/workflows/release.yml) on GitHub's runners from a commit of
`main` or a `release-v*` branch, and published only after all of its gates passed. Releases share one number N;
the git tag of a release is `controller-v<version>-xbp.<N>`. Its GitHub release notes list its digests, what
changed since the previous release, the upgrade notes, the security fixes, the known issues on each architecture,
what it passed and how to verify it.

| What | Where |
|---|---|
| Controller (linux/amd64, linux/arm64) | `ghcr.io/xbp-europe/ingress-nginx/controller:v<version>-xbp.<N>`, also tagged with its nginx, ModSecurity and Go versions; `controller:v<version>` moves to the latest release of that version |
| Its nginx base image | `ghcr.io/xbp-europe/ingress-nginx/nginx:v<base version>-xbp.<N>` |
| Certgen of the admission webhook jobs | `ghcr.io/xbp-europe/ingress-nginx/kube-webhook-certgen`, rebuilt only when its inputs change |
| Helm chart | `oci://ghcr.io/xbp-europe/charts/ingress-nginx`, every image pinned by digest |

There are three kinds of release:

- **Build:** a new source commit, such as a fix or a new upstream base. Both images are built and checked on
  native amd64 and arm64 runners. A HIGH or CRITICAL vulnerability with a fix, or a Go vulnerability on a call
  path (govulncheck), fails the build. The gates are the smoke test in kind, the full e2e suite, the OWASP CRS
  regression suite, nginx's own tests (with ModSecurity-nginx's and libmodsecurity's) under AddressSanitizer and
  UndefinedBehaviorSanitizer, the Lua modules' own tests under AddressSanitizer, the upgrade from the previous
  release under traffic, and the chart installed in kind from the release's
  digests.
- **OS refresh:** weekly, when Alpine has updates for the released image or DB-IP has a newer GeoIP database.
  One layer is added to the released image, which is not rebuilt. A guard checks that this layer holds exactly
  the Alpine packages it names (each verified with Alpine's signing keys) and the GeoIP database, and nothing
  else, before the same gates run.
- **Chart only:** a new chart for the latest release's images, which stay unchanged.

Signatures, SBOMs (CycloneDX), SLSA provenance and the gate attestation are keyless (Sigstore), made by this
repository's `release.yml` on `main` or a `release-v*` branch:

```sh
cosign verify ghcr.io/xbp-europe/ingress-nginx/controller:v<version>-xbp.<N> \
  --certificate-identity-regexp '^https://github.com/XBP-Europe/ingress-nginx/\.github/workflows/release\.yml@refs/heads/(main|release-v[0-9.]+)$' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com
```

Each release's notes give the exact commands for its digests. [VERIFY.md](VERIFY.md) describes every signature and
attestation a release carries, the exact signer identities, and admission policies for Kyverno and the Sigstore
policy-controller, tested against a release.

## What is different from the base

Branch `release-v1.15` is `controller-v1.15.22` plus one commit per change; each message gives the reasons
and how the change was tested.

**nginx base image** (`images/nginx/rootfs/`):

- nginx 1.31.11 instead of 1.27.1, with the Lua modules and libraries of OpenResty 1.31.9.1, and
  OpenResty's nginx core patches for 1.31.11 (`images/nginx/rootfs/patches/`): the ones the base uses,
  regenerated, and the rest of OpenResty's set but three. Among the added ones: `balancer_pool_max_retry`
  (a failed cached upstream connection no longer adds a try beyond `proxy-next-upstream-tries`),
  `http2_subreq_error_wakeup` (an HTTP/2 client that goes away during a Lua subrequest, such as the
  external-auth one, no longer has nginx wake the parent request while the subrequest still runs:
  undefined behaviour) and `upstream_ssl_session_cleanup` (the last cached TLS session of an upstream
  peer is freed). Not taken: `server_header` and `builtin_error_page_footer` (they make nginx call
  itself "openresty" in the Server header, `nginx -V` and error pages) and `no_pool` (OpenResty's
  debugging allocator, not in its releases). njs removed.
- Three nginx fixes from after 1.31.11, unchanged, each dropped with the first nginx release that has it:
  - patch 41, `upstream_upgrade_buffer_hang` (nginx `33add65cffda`): an upgraded connection such as a WebSocket
    no longer stalls when the backend's 101 response header fills `proxy-buffer-size` exactly; tested by
    nginx-tests' `proxy_upgrade.t`;
  - patch 45, `ssl_shutdown_reusable` (nginx `bf52e2adfa31`): when a worker runs out of connections it closes
    idle ones. One TLS client that no longer reads could block that for the whole worker, which then refused
    new connections ("worker_connections are not enough");
  - patch 46, `http2_upstream_frame_limits_per_attempt` (nginx `975050798c05`): the limit of 1,000 PING or
    SETTINGS frames from a backend (`proxy-http-version: "2"`, GRPC) counts per attempt, so a misbehaving
    backend no longer makes the retry on the next one fail. Both are tested in `images/nginx/tests/t/`.
- lua-nginx-module v0.10.32rc9, stream-lua v0.0.20rc5 and lua-resty-core v0.1.35rc4 (OpenResty's release
  candidates after 1.31.9.1, for the bugfixes since) and LuaJIT at a reviewed master commit
  (`images/nginx/rootfs/build.sh`), with OpenResty's companion core patch as patch 42:
  `upstream_keepalive_opt_out` (a Lua balancer keeps its own keepalive settings rather than nginx's default pool,
  which nginx 1.29.7 introduced; an explicit `keepalive`, which ingress-nginx always sets, is unchanged).
- Two fixes nginx has not merged yet, for HTTP/2 to the backend (`proxy-http-version: "2"`, and GRPC), each
  dropped once nginx merges a fix:
  - patch 43, `http2_upstream_goaway_retry` (nginx PR #1724 for nginx issue #1431): a request that raced a
    backend's GOAWAY (a pod stopping, an idle connection closed) was answered 502. The backend never processed
    it, and it is now retried, a POST included, without marking the backend failed;
  - patch 44, `http2_upstream_closed_stream_frames` (nginx PR #2093): a WINDOW_UPDATE, RST_STREAM or PRIORITY
    frame that a backend sent for the previous stream after it closed (RFC 9113 allows it, for example when the
    backend answers a POST before reading the body) failed the next request on that keepalive connection with
    502. It is now ignored. Tested by that PR's nginx-tests files, kept in `images/nginx/tests/t/` until the
    pinned suite has them.
- libmodsecurity 3.0.19 with ModSecurity-nginx 1.0.6, and OWASP CRS 4.32.0. Rule 200009 of `modsecurity.conf` (ours, and libmodsecurity's own since 3.0.19)
  answers a raw `#` in the request target with 400 wherever ModSecurity runs with `SecRuleEngine On`, also
  without CRS.
- The OpenTelemetry module is compiled against this nginx tree, with its patches, not against a stock nginx
  download.
- Alpine 3.25.1 for both build stages, with the newest packages at build time; GNU `patch` is not in the runtime
  image. When Alpine's builder for one architecture stalls, `xbp/apk-overrides` can take named packages for that
  architecture from Alpine edge at an exact version and checksum, until the release's own repository has them
  (none listed at the moment).

**Controller** (one commit per change; `git log controller-v1.15.22..release-v1.15 -- internal cmd pkg
rootfs/etc/nginx` lists them; the earlier ones also carry an `Xbp-Patch:` number):

- `proxy-http-version: "2"` for HTTP/2 (h2c) backends; the default backend always uses HTTP/1.1, and no
  `Connection`/`Upgrade` headers go to HTTP/2 backends.
- GRPC and GRPCS backends follow `proxy-next-upstream-tries` (3 by default) and `proxy-next-upstream-timeout`.
  Before, nothing limited the retries of a GRPC request: with its pods refusing connections, one request was
  retried until the client gave up. A `configuration-snippet` that sets `grpc_next_upstream_tries` or
  `grpc_next_upstream_timeout` itself must drop it, since nginx refuses a duplicate.
- Reloads: `nginx.conf` is written atomically, a reload counts only once nginx confirms it (the old
  workers are gone), and the signal waits for the master's PID file.
- A configuration nginx rejects is saved with the reason, next to the last good one, and puts a Warning
  event on the Ingress that caused it, also for errors inside a location line, or on the controller's ConfigMap
  for errors outside every server block. While nginx keeps running
  the last good configuration, its endpoints keep following the pods.
- Validation before nginx sees it: regex paths (also refused: named capture groups, which nginx makes
  variables of every server), and Ingresses whose upstream names collide.
- `upstream-keepalive-connections: "0"` disables upstream keepalive.
- The initial sync waits for every event handler.
- A backend that is no longer of type ExternalName (its service deleted or changed) stops resolving its old
  external name, which kept sending its requests to the old target.
- ModSecurity rules are loaded once per server instead of once per location, when its locations share them.
- The TLS passthrough proxy waits at most 60 s for the ClientHello and closes a connection that sends none (the
  base, which reads a ClientHello that arrives in several TCP segments too, waits without limit); one that stays
  incomplete still goes to the default backend, and the SNI parser sees only the bytes read.
- A request whose Host header names another host than its request line or HTTP/2's `:authority` is answered with
  400 instead of reaching the backend with that Host (`allow-host-mismatch: "true"` restores the old behaviour).
- Proxy buffer values that nginx refuses, alone or together (`proxy-buffers-number: "2"` without a
  `proxy-busy-buffers-size`, a busy size above all buffers but one, a size in `g`), no longer stop every
  configuration change: the webhook refuses such an Ingress, an Ingress that exists already keeps its last valid
  version, and a ConfigMap value falls back to its default, each with a Warning event.
- `modsecurity-strip-range: "true"` (default off) removes `Range` and `If-Range` where ModSecurity is on, so that
  response body rules see whole responses; byte ranges are then lost there.
- An unknown group name in `ssl-ecdh-curve` no longer stops every configuration change; an Ingress whose https
  `auth-url` is not verified gets an admission warning; the controller's status requests to nginx time out after
  10 s.
- The dynamic configuration (backends, servers, certificates, TCP/UDP) goes over mutually authenticated
  TLS 1.3 on Unix sockets in a 0700 directory, not over the loopback ports, which anything in the pod's network
  namespace could reach (ported from forkline/ingress-nginx, GHSA-6jvq-g3rh-vrh3).

**Helm chart** ([`distribution/chart/`](distribution/chart/README.md): the upstream chart plus an overlay of
defaults and templates; its README lists each key and why):

- Every image pinned by digest, the certgen of the admission webhook jobs included.
- Defaults for these images in any cluster, each of which an environment can override: a PodDisruptionBudget
  that a stuck pod cannot block, a PriorityClass (`preemptionPolicy: Never`, kept by Helm on rollback and
  uninstall), a `preStop` wait and a 300 s grace period, a startup probe, `use-forwarded-headers` and
  `enable-real-ip` off, the DB-IP GeoIP database of the image instead of a MaxMind download,
  `error-log-level: info` (ModSecurity logs its findings at `[info]`), `annotation-value-word-blocklist`, and the
  admission webhook with `failurePolicy: Fail`.
- Six alert rules, deployed when an environment enables `prometheusRule`, and tested by
  [`test-rules.sh`](distribution/chart/test-rules.sh) with promtool:
  - `IngressNginxReloadFailed` (critical): the last reload failed, so no change goes live on any host;
  - `IngressNginxControllerMissing` (critical): the controller reports no metrics;
  - `IngressNginxHigh5xxRate`: more than 20 % of a host's requests end with 5xx;
  - `IngressNginxRequestsRefused`: more than 10 requests in 10 minutes on a host answered 400/403 by the
    controller itself (ModSecurity, an allow-list, the Host check) rather than by a backend;
  - `IngressNginxOrphanedIngress`: an Ingress lost its backend within the last day;
  - `IngressNginxCertificateExpiring`: a TLS certificate expires within 14 days.

**Build:** Go 1.27.5 for the controller binaries; `kube-webhook-certgen` is built from this repository with the
same Go on a distroless base pinned by digest (upstream's v1.6.9 carries an old Go with known vulnerabilities).

## Building and testing

[`distribution/`](distribution/README.md) holds the build and the test suites. Every script works on an exact
commit: `distribution/build-ingress-nginx.sh` builds the nginx base and the controller image of `HEAD` and
verifies and scans them; `distribution/smoke/kind-smoke.sh` tests an image in kind.

## Support

Best effort, without an SLA or response times. A daily check ([`cve-check.yml`](.github/workflows/cve-check.yml))
looks for newer upstream releases and known vulnerabilities in everything a release pins and in the published
images, and tracks what it finds in an issue; the weekly OS refresh picks up Alpine's security updates. Bugs and
questions go to
[issues](https://github.com/XBP-Europe/ingress-nginx/issues); vulnerabilities go through private reporting
([SECURITY.md](SECURITY.md)); contributions are welcome ([CONTRIBUTING.md](CONTRIBUTING.md)).

## Usage warnings

These still apply, as they did upstream: do not use ingress-nginx in multi-tenant clusters. It assumes that
whoever can create Ingress objects is an administrator of the cluster (see the
[FAQ](https://kubernetes.github.io/ingress-nginx/faq/#faq)).

## Dynamic modules

The nginx in the base image carries patches that change some of its internal structures, and every
dynamic module in the image is compiled against them. A third-party module built against a stock nginx of
the same version may not be compatible: build it against `images/nginx/rootfs` of this repository.

## Documentation

`docs/` is the upstream documentation, carried over; it does not describe the changes above. The commit
messages do.

## License

Apache License 2.0, see [LICENSE](LICENSE) and [NOTICE](NOTICE). The images contain third-party software
under its own licenses.

NGINX is a registered trademark of F5, Inc. Kubernetes is a registered trademark of The Linux Foundation.
