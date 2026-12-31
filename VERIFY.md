# Verifying a release

Everything a release publishes is signed keyless (Sigstore) by this repository's release workflow,
[`release.yml`](.github/workflows/release.yml), running on `main` or a `release-v*` branch. Nothing is signed
with a long-lived key. This page shows how to check that, from the command line and in a cluster's
admission control. Every command and policy on it was run against release 16.

## The signer

| | |
|---|---|
| OIDC issuer | `https://token.actions.githubusercontent.com` |
| Identity, a release from `main` | `https://github.com/XBP-Europe/ingress-nginx/.github/workflows/release.yml@refs/heads/main` |
| Identity, a release from `release-v1.15` | `https://github.com/XBP-Europe/ingress-nginx/.github/workflows/release.yml@refs/heads/release-v1.15` |
| Either (regular expression) | `^https://github\.com/XBP-Europe/ingress-nginx/\.github/workflows/release\.yml@refs/heads/(main\|release-v[0-9.]+)$` |

Pin the exact identity of the branch you take releases from (today every release comes from `main`); the
expression accepts every release branch. A signature from another branch fails the exact check with a
message that names the identity it found.

Signatures and attestations are Sigstore bundles (v0.3) stored as OCI 1.1 referrers of the image, not as
`.sig` or `.att` tags. Verify them with cosign 3 (tested with 3.1.6); older tools that look only for tags find
nothing.

### Client versions for Sigstore's move to P-384 keys

Sigstore is moving its trust root and its service keys (Fulcio, Rekor) to ECDSA P-384. Its staging root moved on
2026-12-18 ([root-signing-staging #511](https://github.com/sigstore/root-signing-staging/issues/511)); the
production move has no announced date ([root-signing #1796](https://github.com/sigstore/root-signing/issues/1796)).
After it, a client too old to read the new root fails every verification, and an admission policy built on such a
client refuses every image. Sigstore's minimum versions
([sigstore-conformance #440](https://github.com/sigstore/sigstore-conformance/issues/440)):

| Tool | Reads a P-384 trust root from | Verifies against P-384 service keys from |
|---|---|---|
| cosign | v3.0.0 | v3.1.7 |
| `gh attestation verify` | v2.54.0 | v2.108.0 |
| Sigstore policy-controller | v0.15.0 | not stated yet |

Use cosign v3.1.7 or later (the release workflow signs with v3.1.7), and do not pass `--ca-roots` or set
`SIGSTORE_ROOT_FILE`: those override paths fall back to an older TUF client that cannot read a P-384 root.
Kyverno is not on Sigstore's list; this page will say which Kyverno versions verify against the P-384 root once we
have tested them.

## What each image carries

| Image | On the index (the digest in the chart and the release notes) | On each platform image |
|---|---|---|
| controller | signature; gate attestation (`https://github.com/XBP-Europe/ingress-nginx/attestation/gate/v1`); chart attestation (`…/attestation/chart/v1`) | SBOM (CycloneDX), SLSA v1 provenance |
| nginx base | signature | SBOM, SLSA v1 provenance |
| kube-webhook-certgen | signature | SBOM, SLSA v1 provenance |
| Helm chart (`oci://ghcr.io/xbp-europe/charts/ingress-nginx`) | signature | |

The gate attestation records that the release passed every check of its gate (the build checks on both
architectures, the smoke test, the e2e suite, the OWASP CRS regression suite, nginx's own tests under
AddressSanitizer), with the run that did it. The chart attestation binds the release's chart, by digest, to
the controller it was tested with.

## Staging

Before its gate runs, a release's images are pushed to `ghcr.io/xbp-europe/ingress-nginx/staging/…`, and its
chart to `ghcr.io/xbp-europe/ingress-nginx/staging/charts/ingress-nginx`. These packages are public: GitHub
gives a package that a public repository's workflow creates the repository's visibility. The release deletes
them once it is published; a build whose gate refused it stays there until the next release is published. A
staged image is signed by `release.yml` like a release, also when its gate then refuses it, so a valid
signature alone does not make an image a release. A release is what passed its gate and was published:

- the controller carries the gate attestation (above), which only a gate that passed adds;
- the release record (the tag `xbp-rev/<N>`) and, from release 17, the signed manifest `release-<N>.json` on
  the GitHub Release (below) name every digest of release N: controller, nginx base, certgen and chart;
- its images are under `ghcr.io/xbp-europe/ingress-nginx/{controller,nginx,kube-webhook-certgen}` and its chart
  under `oci://ghcr.io/xbp-europe/charts/ingress-nginx`, never under `staging/`.

Deploy from the published paths only, and verify the controller's gate attestation; for the nginx base and
certgen, which carry no gate attestation, check their digests against the release's manifest or record. The
admission policies below refuse every image from `staging/`.

## GitHub artifact attestations (from release 17)

Each index a release builds (controller, nginx base, and certgen when the release built it) also carries a
SLSA v1 build provenance attestation made by the reusable workflow
[`provenance.yml`](.github/workflows/provenance.yml) in jobs of its own: its certificate names
`provenance.yml` as the signer workflow, an identity no build or staging step of the release run can sign as
(GitHub's way to SLSA Build Level 3). It is stored in the registry next to the image and in GitHub:

```sh
gh attestation verify oci://ghcr.io/xbp-europe/ingress-nginx/controller@<index> --owner XBP-Europe \
  --signer-workflow XBP-Europe/ingress-nginx/.github/workflows/provenance.yml
```

## With cosign

Take the digests from the release notes (`<index>`, `<amd64>`):

```sh
ID=https://github.com/XBP-Europe/ingress-nginx/.github/workflows/release.yml@refs/heads/main
ISSUER=https://token.actions.githubusercontent.com
C=ghcr.io/xbp-europe/ingress-nginx/controller

# the signature of the controller (likewise the nginx base and certgen, by their index digests)
cosign verify "$C@<index>" --certificate-identity "$ID" --certificate-oidc-issuer "$ISSUER"

# the gate, and the chart it was released with
cosign verify-attestation --type https://github.com/XBP-Europe/ingress-nginx/attestation/gate/v1 \
  "$C@<index>" --certificate-identity "$ID" --certificate-oidc-issuer "$ISSUER"
cosign verify-attestation --type https://github.com/XBP-Europe/ingress-nginx/attestation/chart/v1 \
  "$C@<index>" --certificate-identity "$ID" --certificate-oidc-issuer "$ISSUER"

# provenance and SBOM, per platform image
cosign verify-attestation --type slsaprovenance1 "$C@<amd64>" --certificate-identity "$ID" --certificate-oidc-issuer "$ISSUER"
cosign verify-attestation --type cyclonedx "$C@<amd64>" --certificate-identity "$ID" --certificate-oidc-issuer "$ISSUER"

# the chart, by the digest in the release notes
cosign verify "ghcr.io/xbp-europe/charts/ingress-nginx@<chart digest>" \
  --certificate-identity "$ID" --certificate-oidc-issuer "$ISSUER"
```

`verify-attestation` prints the attestation; its `payload` is the base64-encoded in-toto statement, for
example the gate's checks: `... | jq -r .payload | base64 -d | jq .predicate`.

From release 17, each GitHub release also carries `release-<N>.json`, a manifest of every digest above, the
chart, the gate and the release record, with its keyless signature `release-<N>.json.sigstore.json`:

```sh
cosign verify-blob --bundle release-<N>.json.sigstore.json \
  --certificate-identity-regexp '^https://github\.com/XBP-Europe/ingress-nginx/\.github/workflows/release\.yml@refs/heads/(main|release-v[0-9.]+)$' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com release-<N>.json
```

## OpenVEX (from release 17)

Each release states which vulnerabilities its controller is not affected by, with the reason, and which it fixed,
as an OpenVEX v0.2.0 document: `vex-<N>.json` on the GitHub release, and the same document as an attestation
(`--type openvex`) on the controller index. The not-affected statements are the findings the daily check
([`check-updates.sh`](distribution/check-updates.sh)) accepts, each with a justification
([`distribution/vex/justifications`](distribution/vex/justifications)) and the recorded reason; "fixed" are the
ids the release's commits name in an `Xbp-Fixes:` trailer (for commits made before that trailer existed:
[`distribution/vex/fixed-before-trailers`](distribution/vex/fixed-before-trailers)).

```sh
cosign verify-attestation --type openvex ghcr.io/xbp-europe/ingress-nginx/controller@<index> \
  --certificate-identity "$ID" --certificate-oidc-issuer "$ISSUER" | jq -r .payload | base64 -d | jq .predicate

# Trivy applies it (tested with Trivy 0.76.2: it finds the attestation and suppresses what it states)
trivy image --vex oci --show-suppressed ghcr.io/xbp-europe/ingress-nginx/controller@<index>
```

## In the cluster: Kyverno

Kyverno 1.20 verifies the bundles from the referrers with an `ImageValidatingPolicy` (tested with 1.20.0).
Kyverno 1.20 no longer runs the older `kyverno.io/v1` `ClusterPolicy` with `verifyImages`. This policy admits
pods with the controller, nginx base and certgen images only by digest and only when signed by the release
workflow, and the controller only with its gate attestation; it also covers the Deployment and Jobs the
chart creates.

```yaml
apiVersion: policies.kyverno.io/v1
kind: ImageValidatingPolicy
metadata:
  name: xbp-ingress-nginx-signed
spec:
  validationActions: [Deny]
  failurePolicy: Fail
  webhookConfiguration:
    timeoutSeconds: 30
  evaluation:
    background:
      enabled: false
  matchConstraints:
    namespaceSelector:
      matchLabels:
        kubernetes.io/metadata.name: ingress-nginx   # the controller's namespace
    resourceRules:
      - apiGroups: [""]
        apiVersions: [v1]
        operations: [CREATE, UPDATE]
        resources: [pods]
  matchImageReferences:
    - glob: "ghcr.io/xbp-europe/ingress-nginx/*"
  validationConfigurations:
    required: true
    verifyDigest: true   # an image by tag alone is refused
    mutateDigest: false
  attestors:
    - name: release
      cosign:
        keyless:
          identities:
            - issuer: https://token.actions.githubusercontent.com
              subjectRegExp: '^https://github\.com/XBP-Europe/ingress-nginx/\.github/workflows/release\.yml@refs/heads/(main|release-v[0-9.]+)$'
  attestations:
    - name: gate
      intoto:   # not "referrer": Kyverno's cosign verifier takes in-toto attestations only
        type: https://github.com/XBP-Europe/ingress-nginx/attestation/gate/v1
  validations:
    - expression: >-
        images.containers.map(image, verifyImageSignatures(image, [attestors.release])).all(n, n > 0)
      message: the image is not signed by XBP-Europe/ingress-nginx's release workflow
    - expression: >-
        images.containers.filter(image, image.matches('^ghcr[.]io/xbp-europe/ingress-nginx/controller[:@]')).all(image,
        verifyAttestationSignatures(image, attestations.gate, [attestors.release]) > 0)
      message: the controller has no gate attestation from XBP-Europe/ingress-nginx's release workflow
    - expression: >-
        images.all(k, images[k].all(image, !image.matches('(?i)^ghcr[.]io(:443)?/xbp-europe/ingress-nginx/staging/')))
      message: an image from staging/ is not a release (VERIFY.md, Staging)
```

Tested: release 16's controller, nginx base and certgen by digest, and its chart (Deployment and Jobs), are
admitted; refused are the controller by tag without a digest, every image when the identity names another
branch, and the controller when the policy asks for an attestation type it does not carry. The last
validation, which refuses an image from `staging/` in every container list (containers, init containers and
sidecars, ephemeral containers; a staged build is signed like a release, see Staging), came after these tests.
The first two check `images.containers`, the containers the chart creates.

## In the cluster: Sigstore policy-controller

policy-controller (tested with v0.15.1) verifies bundles only for attestations: for image signatures in the
bundle format it reports "bundle support for image signatures is not yet implemented". The controller can
therefore be verified by its gate attestation, which also proves the release workflow's signature; the
nginx base and certgen carry no attestation on their index and cannot be verified by policy-controller
today.

```yaml
apiVersion: policy.sigstore.dev/v1beta1
kind: ClusterImagePolicy
metadata:
  name: xbp-ingress-nginx-signed
spec:
  images:
    - glob: "ghcr.io/xbp-europe/ingress-nginx/controller*"
  authorities:
    - name: release-gate
      signatureFormat: bundle
      keyless:
        url: https://fulcio.sigstore.dev
        identities:
          - issuer: https://token.actions.githubusercontent.com
            subjectRegExp: '^https://github\.com/XBP-Europe/ingress-nginx/\.github/workflows/release\.yml@refs/heads/(main|release-v[0-9.]+)$'
      ctlog:
        url: https://rekor.sigstore.dev
      attestations:
        - name: gate
          predicateType: https://github.com/XBP-Europe/ingress-nginx/attestation/gate/v1
```

policy-controller acts only in namespaces labelled `policy.sigstore.dev/include=true`, and there it refuses
every image no policy matches, the chart's certgen Jobs included. Admitting certgen without verification
takes a policy of its own, which states exactly that:

```yaml
apiVersion: policy.sigstore.dev/v1beta1
kind: ClusterImagePolicy
metadata:
  name: xbp-ingress-nginx-certgen-unverified
spec:
  images:
    - glob: "ghcr.io/xbp-europe/ingress-nginx/kube-webhook-certgen*"
  authorities:
    - name: not-verifiable-by-policy-controller
      static:
        action: pass
```

Tested: release 16's controller (by digest, and by its release tag, which policy-controller resolves) and its
chart are admitted with both policies; refused are the controller when the identity names another branch,
and when the policy asks for an attestation type it does not carry. Images from `staging/` match neither glob,
so policy-controller refuses them; keep it that way when you widen a glob.
