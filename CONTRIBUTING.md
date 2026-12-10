# Contributing

Issues and pull requests are welcome. We handle them on a best-effort basis.

## Developer Certificate of Origin

Every commit must be signed off: by adding a `Signed-off-by:` line (`git commit -s`) you certify the
[Developer Certificate of Origin 1.1](https://developercertificate.org/) for that commit. The sign-off must
name the commit's author (name and email). A check on every pull request enforces this. There is no CLA.

## Where a change belongs

- **Controller fixes that are not specific to this distribution** belong in
  [`chainguard-forks/ingress-nginx`](https://github.com/chainguard-forks/ingress-nginx) first; we pick them
  up when we move to a new release of it. If you need one here sooner, open the pull request there and
  link it here.
- **Here:** the nginx base image (`images/nginx/rootfs/`), the build and test tooling, and fixes we carry
  ourselves.

## Pull requests

- Target `main`; we carry the change to the release branches.
- One logical change per commit. The message says what changed and why, and how you tested it; the subject
  follows the history (`fix(controller): …`, `build(nginx): …`).
- Go code is formatted with `gofmt`; tests sit beside the code (`*_test.go`). Add a test for a fix.
- A change someone upgrading has to act on (a changed default, a removed setting, a new requirement) gets an
  `Xbp-Compat:` trailer saying what to do; the release notes list these under "Compatibility". Name the CVE
  or GHSA ids a fix addresses in the message: the notes list them under "Security fixes". The ids it fixes go
  into an `Xbp-Fixes:` trailer as well: the release's OpenVEX document says "fixed" for those only (an id the
  message only cites, such as another project's CVE of the same kind, is not a fix of ours).
- Fill in the pull request template.
- Workflow runs of first-time contributors start after a maintainer approves them.

## Security issues

Not as issues or pull requests: see [SECURITY.md](SECURITY.md).
