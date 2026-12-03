# Security policy

## Reporting a vulnerability

Report vulnerabilities privately through GitHub:
[Report a vulnerability](https://github.com/XBP-Europe/ingress-nginx/security/advisories/new) (the
repository's Security tab). Please do not open a public issue for them.

Include the affected version (image tag or digest, or commit), what is needed to reproduce it (the
Ingress, annotations or ConfigMap settings involved) and the impact as you see it.

When a vulnerability is in code we share with
[`chainguard-forks/ingress-nginx`](https://github.com/chainguard-forks/ingress-nginx) or a component we
build (nginx, libmodsecurity, OWASP CRS, OpenResty's modules), we coordinate with that project before
anything is published.

A CVE that is already public and that a scanner reports in one of our images can go to a normal issue.

## What to expect

Best effort, without an SLA or response times. We track vulnerabilities in the components we build and
fix them in new releases of the maintained line.

## Supported versions

| Line | Based on | Supported |
|---|---|---|
| `release-v1.15` | `chainguard-forks/ingress-nginx` `controller-v1.15.19` | yes |
