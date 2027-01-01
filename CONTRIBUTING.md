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
- Every commit that changes behaviour gets an upgrade decision (see "Upgrade notes" below). Name the CVE
  or GHSA ids a fix addresses in the message: the notes list them under "Security fixes". The ids it fixes go
  into an `Xbp-Fixes:` trailer as well: the release's OpenVEX document says "fixed" for those only (an id the
  message only cites, such as another project's CVE of the same kind, is not a fix of ours). If a test shows
  whether the vulnerability could be used against the controller, by default or only with a setting, say so with a
  line in `distribution/release/exposure`; without one the notes say "unknown, not tested by us".
- An update of libmodsecurity, OWASP CRS or nginx decides on each of that component's lines in
  `distribution/release/known-issues`, which the release notes list: fixed (drop it) or still there (the new
  version). `distribution/release/test-changes.sh` fails until then.
- Fill in the pull request template.
- Workflow runs of first-time contributors start after a maintainer approves them.

## Upgrade notes

Every commit that changes what the controller, its nginx files or the chart do (`internal/`, `cmd/`, `pkg/`,
`rootfs/etc/nginx/`, the chart's templates and values, our chart overlay `distribution/chart/`; tests and test
data aside) carries an upgrade decision in an `Xbp-Compat:` trailer:

- `Xbp-Compat: <what someone upgrading has to do>`: a changed default, a removed setting, a new requirement,
  something now refused or skipped. The release notes list it under "Compatibility".
- `Xbp-Compat: none`: nothing to act on.

The notes say that no change needs action only when every change has a decision. The `upgrade-notes` check
enforces it on every pull request, a release again before it builds anything, and the notes generator once more.

A commit merged without a decision, or with a wrong one, gets its decision in
`distribution/release/compat-reviewed`, one line each (the line wins over the trailer):

```
<commit> none|<note>         the full hash, or at least 12 characters of it
base <tag> none|<note>       the upstream changes up to <tag> (controller-vX.Y.Z), after a base update onto it
```

A base update puts the new hashes into the lines whose commits it rewrote (`compat.py rebase … --write`,
"Moving to a new Chainguard release" in distribution/README.md). A line that still names an old hash keeps
covering its commit (same author, author date and subject, or the same patch) as long as the old commit can be
fetched; otherwise the release names the commit, and its line needs the new hash. Only the release across the base
update matches so: anywhere else, a commit that repeats a listed commit's patch (a reapply after a revert) is
another change and needs its own decision. A base update needs a `base` line for its new upstream tag before the
next release; that line decides on every upstream change since the previous release's base, and on our commits the
rebase dropped, changed or folded into another (`compat.py rebase` lists them): the notes list none of those. The
notes list the note of every `base` line recorded since the previous release, so two base updates between releases
keep both. A `base` line names an upstream tag this repository has (push it with the base update): the
pull-request check and the release refuse any other.

## Security issues

Not as issues or pull requests: see [SECURITY.md](SECURITY.md).
