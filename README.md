# XBP Europe ingress-nginx distribution

A maintained build of the ingress-nginx controller for Kubernetes, kept by XBP Europe: current nginx,
libmodsecurity and OWASP CRS releases, and fixes from running it in production.

> [!IMPORTANT]
> The Kubernetes project [retired ingress-nginx](https://kubernetes.io/blog/2025/11/11/ingress-nginx-retirement/)
> in March 2026, and [`kubernetes/ingress-nginx`](https://github.com/kubernetes/ingress-nginx) is archived. This
> repository is based on [`chainguard-forks/ingress-nginx`](https://github.com/chainguard-forks/ingress-nginx)
> `controller-v1.15.19`, which is based on `kubernetes/ingress-nginx`. It is not affiliated with the
> Kubernetes project, the CNCF, F5 or Chainguard.
>
> If you do not run ingress-nginx yet, look at a [Gateway API](https://gateway-api.sigs.k8s.io/)
> implementation instead.

## Status

**Source only for now.** This branch is what we build and run in production. Images and a Helm chart on
`ghcr.io/xbp-europe` follow once the release pipeline is in place: signed images, SBOMs and provenance for
every release. Until then, this repository publishes no artifacts.

## What is different from the base

Branch `release-v1.15` is `controller-v1.15.19` plus one commit per change; each message gives the reasons
and how the change was tested.

**nginx base image** (`images/nginx/rootfs/`):

- nginx 1.31.10 instead of 1.27.1, with the Lua modules and libraries of OpenResty 1.31.9.1, and the
  OpenResty nginx core patches the base uses regenerated for 1.31.10 (`images/nginx/rootfs/patches/`);
  njs removed.
- libmodsecurity 3.0.17 and OWASP CRS 4.31.0.
- Alpine 3.24.4 for both build stages; GNU `patch` is not in the runtime image.

**Controller** (each commit carries an `Xbp-Patch:` trailer;
`git log --grep '^Xbp-Patch:' controller-v1.15.19..release-v1.15` lists them):

- `proxy-http-version: "2"` for HTTP/2 (h2c) backends; the default backend always uses HTTP/1.1, and no
  `Connection`/`Upgrade` headers go to HTTP/2 backends.
- Reloads: `nginx.conf` is written atomically, a reload counts only once nginx confirms it (the old
  workers are gone), and the signal waits for the master's PID file.
- A configuration nginx rejects is saved with the reason, next to the last good one, and puts a Warning
  event on the Ingress that caused it, also for errors inside a location line. While nginx keeps running
  the last good configuration, its endpoints keep following the pods.
- Validation before nginx sees it: regex paths, and Ingresses whose upstream names collide.
- `upstream-keepalive-connections: "0"` disables upstream keepalive.
- The initial sync waits for every event handler.
- A backend that is no longer of type ExternalName (its service deleted or changed) stops resolving its old
  external name, which kept sending its requests to the old target.
- ModSecurity rules are loaded once per server instead of once per location, when its locations share them.
- The TLS passthrough proxy recovers from a malformed ClientHello.

**Build:** Go 1.26.11 for the controller binaries; the `kube-webhook-certgen` base image is pinned by digest.

## Building and testing

[`distribution/`](distribution/README.md) holds the build and the test suites. Every script works on an exact
commit: `distribution/build-ingress-nginx.sh` builds the nginx base and the controller image of `HEAD` and
verifies and scans them; `distribution/smoke/kind-smoke.sh` tests an image in kind.

## Support

Best effort, without an SLA or response times. Bugs and questions go to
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
