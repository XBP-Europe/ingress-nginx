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

### What is in scope

For nginx itself we follow [nginx's threat model](https://nginx.org/en/security_threat_model.html) (updated
2026-12-24): client traffic, backend responses and DNS answers are untrusted input, while the configuration and
the code loaded into nginx (Lua, third-party modules) are trusted. In this distribution the controller writes that
configuration from Kubernetes objects, so our trust boundary sits one step earlier: an Ingress, its annotations
and the Secrets it names come from whoever may create them in their namespace. A way for such objects to stop
nginx from serving other hosts, or to reach another namespace's backends or Secrets, is in scope here even where
nginx's model treats the resulting configuration as trusted. Snippet annotations, which hand raw nginx
configuration to the Ingress author, are the exception: they are off by default, and whoever enables them trusts
every author who can use them. The Lua code and modules we build are ours to fix, even though nginx's model counts
them as trusted loaded code.

## What to expect

Best effort, without an SLA or response times. We track vulnerabilities in the components we build and
fix them in new releases of the maintained line; a fix for a critical or high vulnerability goes out as a
release of its own, before other changes.

A privately reported vulnerability is fixed in a temporary private fork of its GitHub security advisory,
so that neither the fix nor the discussion is public before the release. The advisory is published, with
credit to the reporter unless they ask otherwise, when the release with the fix is out. The release notes
list the CVE and GHSA ids the release's commits name (section "Security fixes"), and what changed for
anyone upgrading (section "Compatibility").

## Supported versions

| Line | Based on | Supported |
|---|---|---|
| `release-v1.15` | `chainguard-forks/ingress-nginx` `controller-v1.15.22` | yes |

Kubernetes: every release is tested in kind on **1.34, 1.35, 1.36 and 1.37** (the kind smoke test; the full e2e suite runs on 1.35, the version upstream's e2e pins). A new Kubernetes minor joins the nightly within 7 days of a kind node image for it, kind's staging images included, without gating it (1.38: kind's staging image), and the release tests within 30 days of a kind release with its node image; until then it is untested, not unsupported. Each cluster is driven by its own version of kubectl (its node image's), inside kubectl's version skew. A minor that kind and the Kubernetes project no longer maintain leaves the tests with the next release that drops it; the release notes name the tested versions.
