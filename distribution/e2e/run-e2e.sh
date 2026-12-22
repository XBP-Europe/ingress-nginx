#!/usr/bin/env bash
# Run the repository's own e2e suite (test/e2e, Ginkgo, several hundred tests) of one commit against a
# controller image in a throwaway kind cluster.
#
#   distribution/e2e/run-e2e.sh [--commit REV] CONTROLLER_IMAGE BASE_IMAGE      e.g.
#   distribution/e2e/run-e2e.sh localhost/ingress-nginx/controller:v1.15.19-dev.g1234abcd \
#                               localhost/ingress-nginx/nginx:v2.2.26-dev.g1234abcd
#
#   --commit REV              the commit whose test/e2e runs (any git revision)                  [HEAD]
#   FOCUS='\[Annotations\]'   only the matching tests (Ginkgo focus regex)                       [all]
#   E2E_NODES=6               parallel Ginkgo nodes                                              [6]
#   KEEP=1                    keep the cluster afterwards
#   KIND=PATH                 the kind binary                     [distribution/smoke/bin/kind]
#   KNOWN_FAILURES=FILE       the tests known to fail in this environment; empty: none
#                                                                 [distribution/e2e/known-failures.txt]
#
# Result: the run passes when the failed tests are exactly those in KNOWN_FAILURES: one more failure, or a
# different one, fails it, and so does a known failure that now passes (fix the list in the same change).
# With FOCUS, only unknown failures count. Exit 0 passed, 1 failed (or no report), 2 usage.
#
# The suite's test/e2e/run-kind-e2e.sh does the work, from a staged copy of the commit (git archive), with
# SKIP_INGRESS_IMAGE_CREATION (the given image instead of one built from source) and a cluster created here,
# because things differ from upstream's setup; the edits below change only that staged copy, at test time:
#   - kind.yaml gets localStorageCapacityIsolation: false (Docker storage on ZFS, see smoke/kind-smoke.sh)
#   - the base image goes onto the nodes too: some tests start NGINX_BASE_IMAGE as a plain nginx, and the
#     nodes cannot pull from a private registry
#   - ginkgo runs without --fail-fast, and a failed suite still stores and fetches its JUnit report.
# With DOCKER_HUB_MIRROR (CI: ci/docker-hub-mirror.sh), the nodes' containerd pulls Docker Hub images from that
# mirror first: every image of the suite is pinned by digest (moul/grpcbin too), so a mirror cannot change one.
# The cluster's DNS answers the suite's external names itself (see below), so no test depends on DNS outside
# the cluster.
# Own kubeconfig: the current kubectl context is never touched, and the suite runs with HOME an empty
# directory: build/run-in-docker.sh, which builds the e2e binary, mounts $HOME/.kube into its container.
# Results: distribution/e2e/work/<image tag>/.
{  # parsed as a whole before it runs: bash reads a script while executing it, and editing a running
   # script made it execute shifted code
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(git -C "$HERE" rev-parse --show-toplevel)"
KIND="${KIND:-$HERE/../smoke/bin/kind}"
KNOWN_FAILURES="${KNOWN_FAILURES-$HERE/known-failures.txt}"
# Cleanup of the root-owned files the build container leaves in the staged copy.
ALPINE=alpine:3.25.1@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e
CLUSTER=ingress-e2e
COMMIT_REV=HEAD
usage() { sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
while [ $# -gt 0 ]; do
  case "$1" in
    --commit) COMMIT_REV="$2"; shift 2 ;;
    -h|--help) usage ;;
    --*) echo "unknown option $1" >&2; usage ;;
    *) break ;;
  esac
done
[ $# -eq 2 ] || usage
IMAGE="$1"; BASE="$2"
die() { echo "ERROR: $*" >&2; exit 1; }
COMMIT="$(git -C "$REPO" rev-parse -q --verify "$COMMIT_REV^{commit}")" || { echo "--commit $COMMIT_REV is no commit of $REPO" >&2; exit 2; }
SHORT="${COMMIT:0:8}"
[ -x "$KIND" ] || die "kind not found at $KIND"
[ -z "$KNOWN_FAILURES" ] || [ -f "$KNOWN_FAILURES" ] || die "KNOWN_FAILURES file $KNOWN_FAILURES not found"
for t in docker git go jq kubectl make; do command -v "$t" >/dev/null || die "missing tool: $t"; done
docker image inspect "$IMAGE" >/dev/null 2>&1 || docker pull -q "$IMAGE" >/dev/null || die "cannot get $IMAGE"
docker image inspect "$BASE" >/dev/null 2>&1 || docker pull -q "$BASE" >/dev/null || die "cannot get $BASE"
built_from="$(docker image inspect --format '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$IMAGE" 2>/dev/null || true)"
[ -z "$built_from" ] || [ "$built_from" = "$COMMIT" ] ||
  echo "note: $IMAGE was built from ${built_from:0:12}, the suite comes from $SHORT"

tag="${IMAGE##*:}"; tag="${tag%%@*}"
OUT="$HERE/work/$tag"
rm -rf "$OUT"; mkdir -p "$OUT"
W="$HERE/work/run-$$"
mkdir -p "$W"
cleanup() {
  if [ "${KEEP:-0}" != 1 ]; then "$KIND" delete cluster --name "$CLUSTER" --kubeconfig "$W/kubeconfig" >/dev/null 2>&1; fi
  # the build container writes root-owned caches into the copy
  docker run --rm -v "$W:/w" "$ALPINE" sh -c 'rm -rf /w/* /w/.[!.]*' >/dev/null 2>&1; rmdir "$W" 2>/dev/null
}
trap cleanup EXIT
USER_CTX="$(kubectl config current-context 2>/dev/null || true)"

echo "==> test suite of commit $COMMIT ($COMMIT_REV), staged copy"
mkdir -p "$W/src" && git -C "$REPO" archive "$COMMIT" | tar -x -C "$W/src"
# all failures, not only the first: the image's e2e.sh runs ginkgo with --fail-fast
sed -i '/^  "--fail-fast"$/d' "$W/src/test/e2e-image/e2e.sh"
! grep -q -- '--fail-fast' "$W/src/test/e2e-image/e2e.sh" || die "could not drop --fail-fast"
# The JUnit report only survived a green run: e2e.sh (set -e) exits before storing it in a ConfigMap,
# and run-e2e-suite.sh (errexit) aborts before fetching it. Keep going; the report decides.
sed -i 's|^(set -x; ginkgo "${ginkgo_args\[@\]}" /e2e.test)$|(set -x; ginkgo "${ginkgo_args[@]}" /e2e.test) \|\| true|' "$W/src/test/e2e-image/e2e.sh"
sed -i 's|^  e2e --image=nginx-ingress-controller:e2e$|  e2e --image=nginx-ingress-controller:e2e \|\| true|' "$W/src/test/e2e/run-e2e-suite.sh"
grep -q '/e2e.test) || true' "$W/src/test/e2e-image/e2e.sh" && grep -q 'e2e --image=nginx-ingress-controller:e2e || true' "$W/src/test/e2e/run-e2e-suite.sh" ||
  die "could not make the suite keep its JUnit report on failures"
cat >> "$W/src/test/e2e/kind.yaml" <<'EOF'
- |
  kind: KubeletConfiguration
  localStorageCapacityIsolation: false
containerdConfigPatches:
- |-
  [plugins."io.containerd.grpc.v1.cri".registry]
    config_path = "/etc/containerd/certs.d"
EOF

echo "==> ginkgo (temporary GOBIN)"
ginkgo_v="$(sed -n 's#.*github.com/onsi/ginkgo/v2/ginkgo@\(v[0-9.]*\).*#\1#p' "$W/src/test/e2e/run-kind-e2e.sh" | head -1)"
[ -n "$ginkgo_v" ] || die "cannot find the ginkgo version in test/e2e/run-kind-e2e.sh"
GOBIN="$W/bin" GOFLAGS="" go install "github.com/onsi/ginkgo/v2/ginkgo@$ginkgo_v" >/dev/null 2>&1 || die "go install ginkgo failed"

export KUBECONFIG="$W/kubeconfig"
PATH="$W/bin:$(dirname "$KIND"):$PATH"; export PATH
k8s="$(sed -n 's/.*K8S_VERSION=\${K8S_VERSION:-\([^}]*\)}.*/\1/p' "$W/src/test/e2e/run-kind-e2e.sh" | head -1)"
echo "==> kind cluster $CLUSTER (kindest/node:$k8s)"
"$KIND" delete cluster --name "$CLUSTER" >/dev/null 2>&1
"$KIND" create cluster --name "$CLUSTER" --config "$W/src/test/e2e/kind.yaml" --image "kindest/node:$k8s" --retain >/dev/null ||
  die "kind create cluster failed"
if [ -n "${DOCKER_HUB_MIRROR:-}" ]; then
  echo "==> Docker Hub through $DOCKER_HUB_MIRROR on the nodes (Docker Hub when the mirror fails)"
  for node in $("$KIND" get nodes --name "$CLUSTER"); do
    docker exec -i "$node" sh -c 'mkdir -p /etc/containerd/certs.d/docker.io && cat > /etc/containerd/certs.d/docker.io/hosts.toml' <<EOF
server = "https://registry-1.docker.io"

[host."https://$DOCKER_HUB_MIRROR"]
  capabilities = ["pull", "resolve"]
EOF
    docker exec "$node" grep -qxF "[host.\"https://$DOCKER_HUB_MIRROR\"]" /etc/containerd/certs.d/docker.io/hosts.toml ||
      die "$node: the Docker Hub mirror configuration was not written"
  done
fi

# A resolver with DNS-rebinding protection returns nothing for nip.io names of private addresses, and outbound
# DNS can be blocked, so cluster DNS answers the suite's external names itself: <a.b.c.d>.nip.io is a.b.c.d, as
# nip.io answers it (the ExternalName tests); google-public-dns-a.google.com is the cluster's DNS service, which
# answers google-public-dns-b.google.com with 8.8.4.4, as Google's does (the TCP ExternalName test proxies a DNS
# query to the one and asks for the other). The tests still go through cluster DNS, the ExternalName service
# and NGINX; only the answers come from inside the cluster.
echo "==> cluster DNS for the suite's external names"
dns_ip="$(kubectl -n kube-system get service kube-dns -o jsonpath='{.spec.clusterIP}')" && [ -n "$dns_ip" ] ||
  die "no kube-dns service"
kubectl -n kube-system get configmap coredns -o jsonpath='{.data.Corefile}' > "$W/Corefile" ||
  die "no CoreDNS configuration"
python3 - "$W/Corefile" "$dns_ip" <<'PY' || die "cannot extend the CoreDNS configuration"
import sys
path, dns_ip = sys.argv[1:3]
lines = open(path).read().split("\n")
i = lines.index(".:53 {")
lines[i + 1:i + 1] = [
    "    hosts {",
    f"        {dns_ip} google-public-dns-a.google.com",
    "        8.8.4.4 google-public-dns-b.google.com",
    "        fallthrough",
    "    }",
    "    template IN A nip.io {",
    '        match "^(?P<a>[0-9]{1,3})[.](?P<b>[0-9]{1,3})[.](?P<c>[0-9]{1,3})[.](?P<d>[0-9]{1,3})[.]nip[.]io[.]$"',
    '        answer "{{ .Name }} 60 IN A {{ .Group.a }}.{{ .Group.b }}.{{ .Group.c }}.{{ .Group.d }}"',
    "        fallthrough",
    "    }",
]
open(path, "w").write("\n".join(lines))
PY
kubectl -n kube-system patch configmap coredns --type merge \
  -p "$(jq -n --rawfile c "$W/Corefile" '{data: {Corefile: $c}}')" >/dev/null &&
  kubectl -n kube-system rollout restart deployment coredns >/dev/null &&
  kubectl -n kube-system rollout status deployment coredns --timeout=180s >/dev/null ||
  die "CoreDNS did not come up with the suite's names"

echo "==> images onto the nodes"
docker tag "$IMAGE" ingress-controller/controller:1.0.0-dev
workers="$("$KIND" get nodes --name "$CLUSTER" | grep worker | paste -sd,)"
"$HERE/../smoke/kind-load.sh" "$KIND" "$CLUSTER" --nodes "$workers" "$BASE" >/dev/null || die "cannot load $BASE"

echo "==> e2e suite (test/e2e/run-kind-e2e.sh; builds the e2e test image, then runs the suite in the cluster)"
start=$(date +%s)
mkdir -p "$W/empty-home/.kube"
docker_config="${DOCKER_CONFIG:-$HOME/.docker}"
( cd "$W/src" && HOME="$W/empty-home" DOCKER_CONFIG="$docker_config" \
    KIND_CLUSTER_NAME="$CLUSTER" SKIP_CLUSTER_CREATION=true SKIP_INGRESS_IMAGE_CREATION=true \
    NGINX_BASE_IMAGE="$BASE" E2E_NODES="${E2E_NODES:-6}" FOCUS="${FOCUS:-}" E2E_CHECK_LEAKS="" \
    COMMIT_SHA="$SHORT" DEBUG=true test/e2e/run-kind-e2e.sh ) > "$OUT/e2e.log" 2>&1
rc=$?
echo "suite exit code $rc after $(( ($(date +%s) - start) / 60 )) min; log: $OUT/e2e.log"
report="$W/src/test/junitreports/report-e2e-test-suite.xml"
result=1
if [ -f "$report" ]; then
  cp "$report" "$OUT/"
  python3 - "$OUT/report-e2e-test-suite.xml" "$KNOWN_FAILURES" "${FOCUS:-}" <<'PY'
import sys, xml.etree.ElementTree as ET
report, known_file, focus = sys.argv[1:4]
r = ET.parse(report).getroot()
suites = [r] if r.tag == "testsuite" else r.findall("testsuite")
t = sum(int(s.get("tests", 0)) for s in suites); f = sum(int(s.get("failures", 0)) for s in suites)
e = sum(int(s.get("errors", 0)) for s in suites); sk = sum(int(s.get("skipped", 0)) for s in suites)
print(f"tests {t}, failed {f}, errors {e}, skipped {sk}, passed {t - f - e - sk}")
failed = [c.get("name") for s in suites for c in s.findall("testcase")
          if c.find("failure") is not None or c.find("error") is not None]
known = set()
if known_file:
    known = {l.strip() for l in open(known_file) if l.strip() and not l.startswith("#")}
unknown = [n for n in failed if n not in known]
fixed = sorted(known - set(failed)) if not focus else []
for n in failed:
    print(("  known  " if n in known else "  FAIL   ") + n[:160])
for n in fixed:
    print("  PASSED " + n[:160] + " (listed as a known failure: update " + known_file + ")")
ok = not unknown and not fixed
print(f"result: {'passed' if ok else 'FAILED'} ({len(failed)} failed, {len(failed) - len(unknown)} of them known"
      f"{', ' + str(len(fixed)) + ' known failures passed' if fixed else ''})")
open(report + ".result", "w").write("passed" if ok else "failed")
PY
  [ "$(cat "$OUT/report-e2e-test-suite.xml.result" 2>/dev/null)" = passed ] && result=0
else
  echo "no JUnit report (suite did not get that far)"
fi
[ -z "$USER_CTX" ] || [ "$(KUBECONFIG="" kubectl config current-context)" = "$USER_CTX" ] && echo "kubectl context unchanged: $USER_CTX"
# the suite always "succeeds" as a process; the report decides
exit "$result"
exit
}
