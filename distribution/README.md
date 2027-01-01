# Build and test tooling

Everything here works on an **exact commit** of this repository (`--commit REV`, default `HEAD`): the
scripts stage `git archive <commit>` and patch nothing. Uncommitted changes are neither built nor tested.

| Path | What |
|---|---|
| [`build-ingress-nginx.sh`](build-ingress-nginx.sh) | builds the nginx base and the controller image, verifies and scans them |
| [`go-image`](go-image) | the golang build image, pinned by digest (must match `GOLANG_VERSION`) |
| [`geoip/`](geoip/) | downloads and checks the DB-IP country database every controller image carries |
| [`certgen/`](certgen/) | builds `kube-webhook-certgen` natively per architecture, tagged by the hash of its inputs, so a release builds it only when they change (`--print-ref`) |
| [`chart/`](chart/README.md) | the Helm chart overlay (product defaults) and its build |
| [`chart-multiplier`](chart-multiplier), [`chart/chart-version.py`](chart/chart-version.py) | release chart versions `<major>.<minor>.<patch × M + N>`: the multiplier table per chart minor line, the refusal at N ≥ M, the ordering check against the published versions, and the N ≥ 0.9 × M alert |
| [`smoke/`](smoke/) | smoke test in kind with synthetic inputs, and the `nginx -t` snapshot check |
| [`e2e/`](e2e/), [`nginx-tests/`](nginx-tests/), [`go-tests/`](go-tests/), [`lua-tests/`](lua-tests/), [`crs-tests/`](crs-tests/), [`perf/`](perf/) | the other test suites |
| [`check-updates.sh`](check-updates.sh) | reports newer upstream releases of everything pinned |
| [`mirror/`](mirror/) | the mirror of the public releases into a private registry (`mirror.sh`, which the private ghcr.io pipeline runs hourly: verified at the source, copied by digest with every referrer, tagged without moving a tag, verified again, a mirror record per release) |
| [`refresh/`](refresh/) | the OS/GeoIP refresh of a released build (`build-refresh.sh`: one layer appended by digest, the `.apk` set of the exact packages installed; `detect.sh` and `decide.sh`: whether the weekly `os-refresh.yml` starts one) and the refresh guard (`guard.py`, steps 2–4 of plan §9.5: layers, the layer file by file, the whole filesystem against the baseline and the `.apk` set verified with Alpine's keys pinned in [`refresh/keys/`](refresh/keys/README.md), the config), with its fixture suite |
| [`release/`](release/) | release revision numbers: N from `REVISION_FLOOR` and the `xbp-rev/*` tags, the reservation tag that carries the release record, the states and the terminal tag `xbp-abandoned/<N>`; the staging of a release build (`stage.sh`: the multi-arch index, an SBOM and a SLSA v1 provenance per platform from `provenance.py`, the signature; the gate's pull of a staged digest) and its gate attestation (`gate.sh`); the release record (`record.py`); the release chart (`chart.sh`: version, build with every image pinned, render, image and order checks, push) and its chart attestation (`gate.sh chart-*`); the publication (`publish.sh`: exactly the record's digests and the attested chart, copied with their signatures and attestations, signed, tagged, verified, then the moving tag); the chart gate's install (`chart-gate.sh`: kind with ghcr.io served only by a local registry of the record's digests); the GitHub Release notes (`release-notes.py`); whether a chart-only release may ship its latest release's images (`chart-only.sh`) |
| [`ci/`](ci/) | the daily update check over every maintained line (`cve-check.sh`), the tracking issues of its findings and of failed scheduled workflows, the images of the test suites' jobs (`suite-images.sh`), git as the release's GitHub App (`app-git.sh`), whether each caller of a reusable workflow grants its permissions (`workflow-permissions.py`, in `lint.sh`), and the watchdog the private ghcr.io pipeline runs daily (`watchdog.sh`: scheduled workflows succeeded and enabled, every release reservation finished, tracking issues acknowledged) |
| [`registry/`](registry/) | the registry layer of the release: copies by digest with every signature and attestation (`oras cp -r`), checks a copy, tags that never move, verification with cosign; its tests run against a local registry |
| [`lint.sh`](lint.sh) | ShellCheck, YAML and JSON syntax of this directory and `.github/` |

Requirements: Docker with buildx, git, make, curl, gpg, python3; about 15 GB free for Docker.

## Build

```bash
distribution/build-ingress-nginx.sh --verify-only               # stage HEAD, verify every pinned source
distribution/build-ingress-nginx.sh                             # build both images locally (long: compiles nginx)
distribution/build-ingress-nginx.sh --base-image REF            # controller only, on an existing base (minutes)
distribution/build-ingress-nginx.sh --arch arm64                # arm64 images (tags -arm64; QEMU on amd64)
distribution/build-ingress-nginx.sh --registry REG --revision dev --push   # push a dev build
```

| Step | What | Fails when |
|---|---|---|
| 1 preflight | tools, free space, registry credentials (`--push`), that `linux/<arch>` containers run | a tool or credentials are missing |
| 2 source | stages the commit; reads `TAG` (checked against the nearest upstream `controller-v*` tag, not a `-xbp.<N>` release tag), `images/nginx/TAG`, `GOLANG_VERSION` and `go-image` | the versions disagree |
| 3 sources | downloads every archive the base build fetches, checks its sha256, PGP-verifies nginx; warns when the golang image or Go has moved on | a checksum or signature differs |
| 4 base | builds the nginx base from `images/nginx/rootfs`; its git fetches retry, and use `GITHUB_TOKEN` or `gh auth token` when present (BuildKit secret: GitHub limits anonymous git per IP) | the compile fails |
| 5 controller | `make build` (Go, cross-compiled for `--arch`) and `make image` on that base, then one layer with the GeoIP database and the labels of the commit | |
| 6 verify | controller release and build; architecture of the image and its Go binaries; exact nginx, libmodsecurity and Go versions; ModSecurity and the CRS load (every rule file included); the same PCRE in nginx and ModSecurity; every dynamic module loads and `ldd` finds every library; OpenTelemetry traces; `drop-alias-root`; no GNU `patch`; GeoIP lookups; `nginx -t` on the smoke snapshot | any of them |
| 7 scan | Trivy, its image signature verified first (`registry/verify-trivy.sh`: Aqua's release workflow at the pinned version; report and CycloneDX SBOM in `--report-dir`), govulncheck on the three Go binaries | a fixable HIGH/CRITICAL finding or a reachable Go vulnerability, unless `--allow-findings` (trials); an OS package whose fix Alpine has not yet published for that architecture (its index has the image's version only) is reported as waiting for Alpine, not failed, until `ALPINE_WAIT_UNTIL` (a dated exception; `check-updates.sh` warns while aarch64 lags) |
| 8 push | `--push`: base, then the controller built on the base **by digest**; the build record `build.json` (commit, versions, the pushed digests, Go image, GeoIP database) and an SBOM of the base next to the controller's, for the release's attestations | the registry refuses it |

`--work-dir` (default `distribution/work/`) holds the staged source with the Go caches the build container
leaves (root-owned); in CI keep it outside the checkout. `TRIVY_CACHE` (env) keeps Trivy's database between
runs. To test the push path without a real registry: `docker run -d -p 127.0.0.1:5000:5000 registry:2` and
`--registry localhost:5000/ingress-nginx --revision dev --push`.

### Tags and labels

| Tag | Example | Meaning |
|---|---|---|
| dev build | `controller:v1.15.19-dev.g1a2b3c4d` | any build of a commit (`--revision dev`, the default) |
| release build | `controller:v1.15.19-xbp.g1a2b3c4d` | the build of a release (`--revision release`), staged and gated before it has a number |
| release | `controller:v1.15.19-xbp.15` | one release (a build, an OS/GeoIP refresh or a chart-only change): the number reserved after the gate, tagged on the gated digest; never moves |
| base image | `nginx:v2.2.26-xbp.15` | `<images/nginx/TAG>-<revision>` of the build that built it |

The controller reports the tag of its build (`v1.15.19-xbp.g1a2b3c4d`), not the release number: the number
is reserved after the gate, which tests the exact digest that is published, so no build contains it. An
OS/GeoIP refresh keeps the build's binary and reports its build.

What is inside is in labels, not in the tag: `org.opencontainers.image.source` and `.revision` name this
repository and the commit, `.version` what the controller reports; the GeoIP database has
`eu.xbp-europe.geoip.{source,release,sha256}`.

### GeoIP database

DB-IP's free "IP to Country Lite" (CC BY 4.0) uses MaxMind's record layout, so the controller's GeoIP2
integration loads it under the GeoLite2 name: `use-geoip2: "true"` and `--maxmind-edition-ids=GeoLite2-Country`
(the chart overlay sets both), no MaxMind key, nothing downloaded at pod start. nginx then has
`$geoip2_country_code` and the other country variables for `$remote_addr`.

- Every build adds it as one layer (`geoip/fetch-dbip.sh`: month, link and SHA1 from DB-IP's download page;
  SHA1, MaxMind metadata marker, "DBIP"/"Country" and size checked). It changes monthly, so it is the one
  input not pinned in the repository.
- `geoip/check-lookup.sh IMAGE` looks up fixed addresses with the image's own nginx; a wrong answer fails
  the build.
- **An image without the database must never run with `use-geoip2`:** the controller then disables GeoIP2,
  and every snippet that uses `$geoip2_country_code` makes the whole configuration invalid. `--no-geoip` is
  for offline trials only.
- Pages that use the data must credit DB-IP ("IP Geolocation by DB-IP", https://db-ip.com).

## Tests

Each script's header has its options; results go to the script's `work/` directory (git-ignored).

| Script | What | Needs |
|---|---|---|
| `smoke/kind-smoke.sh IMAGE` | the chart with this overlay in kind, the synthetic inputs in `smoke/inputs/`; routing, headers, cookies, GeoIP, ModSecurity, client certificates, reloads, a rejected snippet, proxy buffer values nginx would refuse, recovery, and the checks of our controller changes; the generated `nginx.conf` must equal `smoke/snapshots/nginx.conf` (`UPDATE_SNAPSHOT=1` after a reviewed change); with `DIAG_DIR`, a failed check keeps its evidence (controller logs, `nginx.conf`, Ingresses, events), which the workflows upload as the artifact `smoke-diag-*` | kind, kubectl, helm (`smoke/fetch-tools.sh DIR` fetches pinned ones) |
| `smoke/upgrade-under-traffic.sh FROM_VERSION IMAGE` | a helm upgrade from a published chart (release N-1; with `FROM_CHART=https://kubernetes.github.io/ingress-nginx` and `4.15.1`, the last chart of kubernetes/ingress-nginx) to IMAGE with the commit's chart, in kind, two replicas, under HTTP/1.1, h2 and WebSocket traffic: every request must succeed (`suites.yml`, so also the release gate); `UPGRADE_SET='--set controller.updateStrategy.type=Recreate'` is the negative control | Docker, kind, helm, python3 |
| `smoke/nginx-t-snapshot.sh IMAGE` | `nginx -t` on the snapshot in the image, no cluster (step 6 of the build) | Docker |
| `smoke/kind-load.sh KIND CLUSTER [--nodes N] IMAGE...` | loads images into a kind cluster for the Docker host's platform only (`docker save --platform`, then `kind load image-archive`), which Docker's containerd image store needs; used by the kind-based scripts above and by e2e and perf | Docker, kind |
| `e2e/run-e2e.sh CONTROLLER BASE` | the repository's e2e suite (`test/e2e`) in kind; passes only when exactly the tests in `e2e/known-failures.txt` fail | kind |
| `image-manifest.sh` | the controller image as intended: nginx's configure flags and modules exactly as the commit's `build.sh`, hardening flags, OpenSSL 3, user www-data (UID 101), `cap_net_bind_service` on exactly the controller, nginx and dumb-init, no setuid/setgid or world-writable file; run by the build and by the refresh's checks | Docker, python3 |
| `nginx-tests/run-lua-module-tests.sh` | lua-nginx-module's and stream-lua-nginx-module's own tests (curated: `images/nginx/tests-lua/files.txt`) and ours (`images/nginx/tests-lua/t/`) against the commit's nginx, patch series and Lua modules under AddressSanitizer, LuaJIT with system malloc, API checks and asserts | Docker |
| `nginx-tests/run-nginx-tests.sh` | nginx's own test suite against the commit's nginx and patch series, built with AddressSanitizer or (`--sanitizer ubsan`) UndefinedBehaviorSanitizer, plain and (`--mode`) with file and thread-pool AIO; with ModSecurity-nginx's own tests (the module loaded) and libmodsecurity's `make check` under the same sanitizer | Docker |
| `go-tests/run-go-fuzz.sh` | Go native fuzzing of the annotation validators and the regex path check (`go test -fuzz`), nightly 5 minutes per target | Docker |
| `go-tests/run-go-tests.sh` | the Go unit tests (`make test`: every package but the e2e suite, with envtest) | Docker |
| `lua-tests/run-lua-tests.sh` | the Lua unit tests (`rootfs/etc/nginx/lua/test`); `--coverage`: line coverage of the controller's Lua (luacov, pinned) | Docker |
| `registry/test-registry.sh` | the registry layer against a local registry: digests and referrers survive a copy, verification and its refusals, tags | Docker |
| `crs-tests/run-crs-tests.sh IMAGE` | OWASP CRS's regression suite (go-ftw) against the image's libmodsecurity and rules | Docker |
| `perf/run-perf.sh IMAGE…` | reload times, throughput and memory of images compared in kind | kind, kubectl, helm |
| `perf/startup-scale.sh IMAGE` | start-up at scale in kind: 300 and 1,000 Ingresses (some with their own TLS Secret, some with the CRS) applied at once, then controller restarts: time to Ready and until the last Ingress answers, reloads, memory (`perf.yml`, weekly, for main's nightly) | kind, kubectl, helm |
| `certgen/build-certgen.sh` | builds `kube-webhook-certgen` natively (`--arch`), checks the binary's Go version and architecture, gated on Trivy and govulncheck; with `--push --report-dir` the build record and SBOM | Docker |
| `check-updates.sh` | newer releases and known vulnerabilities of everything the commit pins | network |
| `release/test-revision.sh` | revision numbers against a throwaway remote: the floor, concurrent reservations, records the release refuses, abandoning | git |
| `ci/test-watchdog.sh` | the watchdog against a stub GitHub API and a throwaway remote: in order, and each kind of miss | git |
| `ci/test-track-findings.sh` | the daily check's tracking issue against a stub gh: what is new (the label `acknowledged` dropped), only gone or the same findings read differently (a branch's commit, code-scanning alerts under new numbers) | jq |
| `refresh/test-guard.sh` | the refresh guard on real refreshes of pinned Alpine baselines: the normal ones and a GeoIP-only one pass or go to manual review, each bad candidate of plan §9.5 fails at its step (downloads Alpine packages) | Docker |
| `refresh/test-detect.sh` | the weekly refresh's detection (`detect.sh`) and decision (`decide.sh`) against a stub docker and crane: a failed simulation fails, an update on one architecture only waits until every architecture can be refreshed | jq |
| `release/test-chart.sh` | the release chart against a local registry: version, pinned images, the render check against the dev chart, ordering, push by digest, the chart attestation, and their refusals | Docker |
| `release/test-publish.sh` | two releases staged, gated, recorded, chart-attested and published against a local registry: the tags, the verification at the public paths, the moving tag, a re-run that changes nothing, a reused certgen, and nothing copied or tagged without the gate and chart attestations; then mirrored (`mirror/mirror.sh`): copies, tags, verification, mirror records, a withdrawn release skipped, a moved tag refused | Docker |
| `release/test-stage.sh` | the staging and the gate of a release against a local registry: the index, the attestations and signature as `registry.sh verify` requires them, the provenance, the staged record, the gate's pull of a staged digest, the gate attestation and its verification, and their refusals | Docker |

## CI (GitHub Actions)

| Workflow | When | What |
|---|---|---|
| `build-verify.yml` | every pull request; pushes to `main`, `release-v*` and `update/**` | lint, the Go, Lua and chart (helm-unittest) unit tests, both images built and verified on native amd64 and arm64 runners (every step above but push), the smoke test on amd64. Its checks and `dco` are required to merge |
| `dco.yml` | every pull request | every commit is signed off |
| `workflow-audit.yml` | pull requests, pushes to `main`, weekly (Wednesday 04:37 UTC), by hand | zizmor on the workflows, its findings in the Security tab (code scanning); on pull requests, dependency review fails on a new dependency under a licence we do not take (strong copyleft, source-available) |
| `nightly.yml` | daily 01:47 UTC, by hand, and pull requests that change it, `build-verify.yml` or `suites.yml` | `build-verify` with the smoke test on arm64 too, then `suites.yml`. A scheduled or manual run that fails opens or updates the issue "CI: nightly failed" |
| `os-refresh.yml` | Mondays 06:23 UTC, by hand | the OS/GeoIP refresh: pending `apk` updates of the latest published release on both architectures and DB-IP's current database; when either changed, `release.yml` in mode refresh (one layer on the original builds, the refresh guard, the same gate, chart and publication). A failed run opens "CI: os-refresh failed" |
| `suites.yml` | called by `nightly.yml` and by `release.yml`'s gate | on amd64: the full e2e suite (no known failures), CRS's regression suite, nginx's tests under AddressSanitizer and UndefinedBehaviorSanitizer and the kind smoke on Kubernetes 1.34, 1.35 and 1.36 (build-verify runs it on 1.37), on the nightly's build or on a release's staged digests |
| `cve-check.yml` | daily 05:13 UTC, by hand, and pull requests that change the check (issue step dry-run) | `check-updates.sh` on `main` and every `release-v*` branch, Trivy on the published images, the open code-scanning alerts; its findings go into the issue "Updates or vulnerabilities to assess", kept current and closed when none are left. A failed run opens "CI: cve-check failed" |
| `release.yml` | by hand, on `main` or a `release-v*` branch; with `revision` N: the recovery of release N | in mode build (the default) the release of that branch's commit, in mode refresh an OS/GeoIP refresh of its latest release, in mode chart-only a new chart for its latest release's images, unchanged (only when nothing since that release's commit reaches the images: `release/chart-only.sh`), gated by the smoke test (plan §6, §7, §8): both architectures built as a release (`--revision release`) and staged by digest in the packages `ghcr.io/xbp-europe/ingress-nginx/staging/…` (public, not releases: [VERIFY.md](../VERIFY.md#staging); deleted once the release is published, `release/delete-staging.sh`) with an SBOM and a provenance per platform and the signatures, keyless under `release.yml`'s identity (certgen too when its inputs changed, otherwise the published one); the gate on exactly those digests (smoke on both architectures, `suites.yml`) and its attestation; then, with the GitHub App's token and once `distribution/REVISION_FLOOR` exists (cutover), the number N (`xbp-rev/<N>` with the release record), the chart with N (checked, staged, installed in kind with ghcr.io served only from the record's digests, attested), the publication (`publish.sh`, environment `release`), the release tag and the GitHub Release. The recovery publishes a reserved N again from its record, never rebuilding. A failed run opens "CI: release failed" |
| `provenance.yml` | called by `release.yml` after staging | SLSA v1 build provenance of each index the release built (GitHub artifact attestations, `actions/attest-build-provenance`), signed as this reusable workflow, pushed next to the image |
| `scorecard.yml` | pushes to `main`, Thursdays 03:29 UTC, branch protection changes | OpenSSF Scorecard: its results in the Security tab and published to api.scorecard.dev (`ossf/scorecard-action`, the one third-party action, allowed by commit in the Actions policy) |
| `perf.yml` | Sundays 03:11 UTC, by hand, and pull requests that change it or `distribution/perf/` | `perf/run-perf.sh`, two rounds: reload time, throughput and latency (a CRS host and a plain host) and memory of the latest release against main's newest nightly build (its `images-amd64` artifact), in kind, then `perf/startup-scale.sh` for that nightly; the summaries in the job summary. A failed scheduled run opens "CI: perf failed" |

**Docker Hub:** every job that pulls a Docker Hub image first runs `ci/docker-hub-mirror.sh`, so the runner's
Docker daemon pulls through `mirror.gcr.io` (Google's read-only cache of Docker Hub, no Docker Hub token) and
from Docker Hub only when the mirror fails. Docker Hub's anonymous rate limit and outages of its login service
then do not stop a build. The images are pinned by digest, so the mirror's copy is the same image. The build's
platform probe and the e2e cluster's containerd use the mirror too; Trivy comes from `ghcr.io/aquasecurity/trivy`,
Aqua's copy with its signature.

**Dependency updates:** Renovate (the Mend Renovate app, configured in
[`.github/renovate.json`](../.github/renovate.json)) opens pull requests on Mondays, for releases at least five days
old, for what this repository pins itself: the GitHub Actions, the images and tools of `distribution/`, and the
Alpine and distroless bases of the nginx and certgen builds. New majors, and Alpine or Go minors, wait for approval
on its dependency dashboard. A tool that a `fetch-tools.sh` downloads needs its sha256 lines updated from the
project's own checksum file in the same pull request; until then the download is refused. The controller's Go
modules come with each new Chainguard release (below), the nginx build's sources are reported by `check-updates.sh`.

## Notes for Ingress authors

- **Snippets** are allowed, but one invalid snippet makes nginx refuse the whole new configuration: no
  change to any host goes live until it is removed. The Ingress behind it gets a Warning event
  (`kubectl describe ingress NAME`), or the controller's ConfigMap if the error is outside every server block
  (its `http-snippet`, `main-snippet` or a setting, a `stream-snippet`), and every controller pod keeps the rejected configuration and the
  reason in `/tmp/nginx/xbp-last-failed.conf` and `.txt`, next to the last good one
  (`/tmp/nginx/xbp-last-good.conf`). A `modsecurity-snippet` replaces the base `modsecurity.conf`: include
  it first, and for blocking write `SecRuleEngine On` after the Include (the Include sets DetectionOnly, and the
  later setting wins; the smoke test checks both orders).
- **Proxy buffers** had the same effect without any snippet before release 26: nginx checks `proxy-buffers-number`,
  `proxy-buffer-size`, `proxy-busy-buffers-size` and `proxy-max-temp-file-size` together (at least 2 buffers; the
  busy size, by default twice the buffer size, at least the buffer size and at most all buffers minus one), and
  the controller checked only each value's type. Now it refuses exactly what nginx refuses
  ([`xbp_buffers.go`](../internal/ingress/annotations/proxy/xbp_buffers.go)): the admission webhook such an
  Ingress; the controller, past the webhook or when a ConfigMap change makes an Ingress invalid, its new version,
  with the Warning event `InvalidProxyBuffers`; and values of the ConfigMap fall back to their defaults, with the
  Warning event `SettingIgnored` on it.
- **HTTP/2 to a backend** (`proxy-http-version: "2"`, h2c): the Ingresses of one backend Service may use
  different versions, each location reuses only its own keep-alive connections (`keepalive … local`, xbp
  patch 0012). Releases without it shared one pool per backend address, where mixed versions broke each
  other: there, switch every Ingress of the backend in one change. No websockets over h2c.
- **Rate limits** (`limit-rps`, `limit-connections`) count per controller pod: with three replicas a client gets up
  to three times the limit. Refused requests get 503, not 429, unless the controller ConfigMap sets
  `limit-req-status-code` and `limit-conn-status-code` (429 tells clients to back off).
- **CORS:** `enable-cors: "true"` alone answers every origin (`Access-Control-Allow-Origin: *`) together with
  `Access-Control-Allow-Credentials: true`, the default. Browsers refuse credentials with `*`, so a site that needs
  cookies breaks, while any site can read the responses that need none. Set `cors-allow-origin` to the origins that
  need access, and `cors-allow-credentials: "false"` where no cookies are needed.
- **`auth-signin`:** the return address (`rd=`) is built from the request's Host header. On a wildcard or default
  host that is whatever the client sent, so let the sign-in service accept only your own domains (oauth2-proxy:
  `--whitelist-domain`). For several sign-ins at once (browser tabs, parallel API calls), oauth2-proxy's
  `--cookie-csrf-per-request` keeps them from overwriting each other's CSRF cookie.
- **ModSecurity rule ids** of your own rules (`modsecurity-snippet`): take them from 1 to 99,999, the range
  ModSecurity keeps for local rules. CRS uses 900,000 to 999,999 and ModSecurity's recommended configuration 200,000
  and up; an id CRS already has makes nginx refuse the configuration ("Rule id: 942100 is duplicated"), as an
  invalid snippet does.
- **`use-forwarded-headers`** (controller ConfigMap, off in our chart): turn it on only behind a proxy that replaces
  the `X-Forwarded-*` headers itself. With it, nginx takes the client's `X-Forwarded-Proto` as the scheme, so
  `https` on a plain-HTTP request skips the HTTPS redirect (`ssl-redirect` and `force-ssl-redirect`), and
  `X-Forwarded-Host` becomes the host of redirects.
- **GeoIP rules** must exempt private and pod addresses, and pages that show the result must credit DB-IP.
- **A change is live** when every controller pod has logged `NGINX runs the new configuration`.

## Moving to a new Chainguard release

Rebase this branch onto the new `controller-v*` tag, resolve conflicts in the files our commits change, update
`TAG`, then run `build-ingress-nginx.sh --verify-only` and the full build and test suites. A checksum
mismatch **without** a version bump means an archive changed under its URL: investigate before building.

The rebase replaces both maintained branches, so it lands without a pull request (whose checks would run on a
merge with the branch it replaces, not on the commit that lands):

1. On the rebased series, `distribution/release/compat.py rebase origin <old main> HEAD --write` puts the new
   hashes of our rewritten commits into `distribution/release/compat-reviewed`; commit that with a sign-off. It
   also lists our commits whose change the rebase altered and those it dropped or folded into another, with the
   first release that has each: the release after the base update lists none of them, so the `base` line for the
   new tag says what they mean for someone upgrading (CONTRIBUTING.md, "Upgrade notes").
2. An org owner pushes the new base tag and the rebased series as the candidate branch `update/<base>`:
   `git push origin refs/tags/controller-v<base> <rebased>:refs/heads/update/v<base>`. The push runs
   `build-verify.yml` on exactly that commit.
3. Review `git range-diff <old base>..<old main> controller-v<base>..update/v<base>`.
4. `distribution/base-update.sh check <candidate> <old main>` (read-only), then `… land <candidate> <old main>`:
   it refuses unless both branches are still at the old commit, every required check is green on the
   candidate, every commit since the base tag has the public committer and its author's sign-off, and
   `compat-reviewed` names no old hash (step 1); then it moves `release-v1.15` and `main` in one atomic
   `--force-with-lease` push under a temporary org-admin bypass of the branch rulesets, removed whatever the
   push does.
5. Delete `update/v<base>`; rebase open pull requests onto the new `main`.
