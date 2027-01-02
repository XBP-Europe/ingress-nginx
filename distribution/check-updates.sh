#!/usr/bin/env bash
# Update check (CI runs it daily). Prints a `WARNING:` line when something a commit pins has a newer
# release, a known vulnerability, or an image tag that moved to a new digest. Never changes anything.
#
#   distribution/check-updates.sh [--commit REV]        REV: any git revision of this repository [HEAD]
#
# Exit: 0 when the check ran (the WARNING: lines are the result; CI counts them), 2 on a usage error.
# Checks the pins of the commit:
# 1. Chainguard: a newer controller-v* release of chainguard-forks/ingress-nginx than the one the commit is
#    based on (its nearest upstream controller-v* tag, not a controller-v*-xbp.<N> release of this repository;
#    else controller-<TAG file>).
# 2. newer upstream releases than the pins of images/nginx/rootfs/build.sh: OWASP CRS, libmodsecurity, the
#    OpenResty Lua modules and LuaJIT (with OpenResty's newest bundle as the reference for every module; a
#    module pinned at a commit counts as <VAR>_TAG, the newest tag that commit contains),
#    nginx (stable or mainline, whichever line build.sh is on), and nginx.org's security advisories against
#    the pinned nginx.
# 3. Go: a newer patch release of the GOLANG_VERSION line.
# 4. every source build.sh compiles in, by the exact commit, against OSV.dev's known vulnerabilities.
# 4b. what reaches no feed: GitHub repository advisories of the compiled-in projects (ModSecurity, its
#    connector, libinjection, Mbed TLS, CRS, OpenResty's modules) against the versions we build, fix-like
#    commits on OpenResty's masters after our pins, the packages of Go's security point releases (go.dev's
#    release history, before the vulndb), and, as information, nginx's GitHub release, F5's NGINX_OSS_VERSION
#    and freenginx's newest advisory; Angie's security fixes that are not ported from nginx (ANGIE_REVIEWED).
#    GH_TOKEN, if set, for the GitHub API.
# 4c. watched changes: pull requests whose merge needs an assessment (WATCH_PRS) and pins that must not move
#    past a version before something is checked (WATCH_PINS).
# 5. digest-pinned images (distribution/, .github/, the nginx and certgen Dockerfiles; distribution/go-image
#    is the Go build image): tag rebuilt under a new digest, or a newer version out.
# Published images are scanned by the release workflows (Trivy), not here.
{  # parsed as a whole before it runs: bash reads a script while executing it, and editing a running
   # script made it execute shifted code
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(git -C "$HERE" rev-parse --show-toplevel)"
COMMIT_REV=HEAD
while [ $# -gt 0 ]; do
  case "$1" in
    --commit) COMMIT_REV="$2"; shift 2 ;;
    *) sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
  esac
done
COMMIT="$(git -C "$REPO" rev-parse -q --verify "$COMMIT_REV^{commit}")" || { echo "--commit $COMMIT_REV is no commit of $REPO" >&2; exit 2; }
SHORT="${COMMIT:0:8}"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
git -C "$REPO" show "$COMMIT:images/nginx/rootfs/build.sh" > "$T/build.sh" 2>/dev/null ||
  { echo "$SHORT has no images/nginx/rootfs/build.sh" >&2; exit 2; }
warn() { echo "WARNING: $*"; }
pin() { # build.sh variable -> its value (the last export wins)
  sed -n "s/^export $1=//p" "$T/build.sh" | tail -1
}
tagpin() { # a module pin as a tag: a commit pin (40 hex) stands for <VAR>_TAG, the newest tag that commit contains
  local p; p="$(pin "$1")"
  if [[ "$p" =~ ^[0-9a-f]{40}$ ]]; then pin "${1}_TAG"; else echo "$p"; fi
}
latest_tag() { # repo url, tag regex (stable releases only)
  git ls-remote --tags --refs "$1" 2>/dev/null | sed 's#.*refs/tags/##' | grep -E "$2" | sort -V | tail -1
}
newest_tag() { # repo url, pinned tag -> the newest tag, the pin if none is newer, empty if the repo is unreachable
  # Release candidates rank below their release (v0.10.32rc6 < v0.10.32 < v0.10.33rc1) and LuaJIT's
  # v2.1-YYYYMMDD by date. Only tags of the pin's form count (as many version parts, a date or none);
  # others (v2.1.0-beta3, v2.0.5-20210302, branches) are ignored.
  git ls-remote --tags --refs "$1" 2>/dev/null | sed 's#.*refs/tags/##' | python3 -c '
import re, sys
def key(t):
    m = re.fullmatch(r"v?(\d+(?:\.\d+)*)(?:-(\d{8}))?(?:rc(\d+))?", t)
    return m and (tuple(map(int, m.group(1).split("."))), int(m.group(2) or 0), int(m.group(3) or 10**9))
form = lambda k: (len(k[0]), k[1] > 0)
tags = sys.stdin.read().split()
best, kb = sys.argv[1], key(sys.argv[1])
for t in tags:
    k = key(t)
    if k and kb and form(k) == form(kb) and k > kb: best, kb = t, k
print(best if tags else "")' "$2"
}
newer() { [ -n "$2" ] && [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -1)" = "$2" ]; }

echo "==> commit $COMMIT ($COMMIT_REV)"
check() { # label, pinned, latest
  if [ -z "$2" ]; then echo "  $1: not pinned"
  elif [ -z "$3" ]; then echo "  $1: $2 (latest unknown)"
  elif newer "$2" "$3"; then warn "$1 $3 is out (we pin $2)"
  else echo "  $1: $2 is current"; fi
}
check_tag() { # label, pinned, newest_tag result
  if [ -z "$2" ]; then echo "  $1: not pinned"
  elif [ -z "$3" ]; then echo "  $1: $2 (latest unknown)"
  elif [ "$3" != "$2" ]; then warn "$1 $3 is out (we pin $2)"
  else echo "  $1: $2 is current"; fi
}

echo "==> Chainguard releases"
based_on="$(git -C "$REPO" describe --tags --abbrev=0 --match 'controller-v*' --exclude 'controller-v*-xbp.*' "$COMMIT" 2>/dev/null ||
  echo "controller-$(git -C "$REPO" show "$COMMIT:TAG" 2>/dev/null | tr -d '[:space:]')")"
check "chainguard-forks/ingress-nginx" "$based_on" "$(latest_tag https://github.com/chainguard-forks/ingress-nginx '^controller-v[0-9]+\.[0-9]+\.[0-9]+$')"

echo "==> upstream releases vs the pins of images/nginx/rootfs/build.sh"
check "OWASP CRS"        "$(pin OWASP_MODSECURITY_CRS_VERSION)" "$(latest_tag https://github.com/coreruleset/coreruleset '^v4\.[0-9]+\.[0-9]+$')"
check "libmodsecurity"   "$(pin MODSECURITY_LIB_VERSION)"       "$(latest_tag https://github.com/owasp-modsecurity/ModSecurity '^v3\.[0-9]+\.[0-9]+$')"
# a commit pin needs its tag: without <VAR>_TAG nothing below can tell when a release replaces it
for v in LUA_NGX_VERSION LUA_STREAM_NGX_VERSION LUA_RESTY_CORE LUA_UPSTREAM_VERSION LUAJIT_VERSION; do
  if [[ "$(pin "$v")" =~ ^[0-9a-f]{40}$ ]]; then
    if [ -n "$(pin "${v}_TAG")" ]; then echo "  $v: commit $(pin "$v" | cut -c1-12), after $(pin "${v}_TAG")"
    else warn "build.sh pins $v at commit $(pin "$v" | cut -c1-12) without ${v}_TAG (the newest tag it contains)"; fi
  fi
done
if [[ "$(tagpin LUA_NGX_VERSION)" == *rc* ]]; then
  # Release candidates (on nginx 1.31.x: the only Lua versions that declare 1.31) follow OpenResty's own
  # set for that nginx line, which OpenResty tags together: every newer tag is reported.
  for m in "lua-nginx-module LUA_NGX_VERSION" "stream-lua-nginx-module LUA_STREAM_NGX_VERSION" \
           "lua-resty-core LUA_RESTY_CORE" "lua-upstream-nginx-module LUA_UPSTREAM_VERSION" "luajit2 LUAJIT_VERSION"; do
    read -r repo var <<<"$m"; p="$(tagpin "$var")"
    check_tag "$repo" "$p" "$([ -n "$p" ] && newest_tag "https://github.com/openresty/$repo" "$p")"
  done
else
  # lua-nginx-module, stream-lua and lua-resty-core only work as a matched set: lua-resty-core checks the
  # exact ngx_lua / stream-lua versions. So the latest *stable* lua-resty-core decides which pair is
  # current (a newer lua-nginx-module alone, e.g. with only an rc of resty-core, is not an update).
  rc="$(latest_tag https://github.com/openresty/lua-resty-core '^v0\.1\.[0-9]+$')"
  base="$(curl -fsSL "https://raw.githubusercontent.com/openresty/lua-resty-core/$rc/lib/resty/core/base.lua" 2>/dev/null)"
  need_http="$(echo "$base" | sed -n 's/.*ngx_lua_version ~= \([0-9]*\).*/\1/p' | head -1)"   # e.g. 10029
  need_stream="$(echo "$base" | sed -n 's/.*ngx_lua_version ~= \([0-9]*\).*/\1/p' | sed -n 2p)" # e.g. 17
  v_http="${need_http:+v0.$(( need_http / 1000 )).$(( need_http % 1000 ))}"
  check "lua-resty-core"   "$(tagpin LUA_RESTY_CORE)"         "$rc"
  check "lua-nginx-module (pair of resty-core $rc)" "$(tagpin LUA_NGX_VERSION)" "$v_http"
  check "stream-lua (pair of resty-core $rc)"       "$(tagpin LUA_STREAM_NGX_VERSION)" "${need_stream:+v0.0.$need_stream}"
fi
# OpenResty's own bundle (util/mirror-tarballs of its newest release tag) as the reference for every C module
# and Lua library the base build compiles in: the release tags above miss the libraries that keep older pins
# (2026-11-23: lua-resty-dns, -lock, -string and lua-cjson were behind OpenResty 1.31.9.1). A pin behind the bundle
# is a WARNING; one ahead of it (a newer release candidate taken on purpose and reviewed in build.sh, such as
# lua-nginx-module v0.10.32rc9 with its companion core patch) is reported on the summary line.
# build.sh variable : the repository's name in OpenResty's bundle (also used by the OSV.dev check below)
OR_BUNDLE="NDK_VERSION:ngx_devel_kit SETMISC_VERSION:set-misc-nginx-module MORE_HEADERS_VERSION:headers-more-nginx-module
  LUA_NGX_VERSION:lua-nginx-module LUA_STREAM_NGX_VERSION:stream-lua-nginx-module LUA_UPSTREAM_VERSION:lua-upstream-nginx-module
  LUA_CJSON_VERSION:lua-cjson LUAJIT_VERSION:luajit2 LUA_RESTY_CACHE:lua-resty-lrucache LUA_RESTY_CORE:lua-resty-core
  LUA_RESTY_DNS:lua-resty-dns LUA_RESTY_LOCK:lua-resty-lock LUA_RESTY_UPLOAD_VERSION:lua-resty-upload
  LUA_RESTY_STRING_VERSION:lua-resty-string LUA_RESTY_MEMCACHED_VERSION:lua-resty-memcached
  LUA_RESTY_REDIS_VERSION:lua-resty-redis"
or_tag="$(latest_tag https://github.com/openresty/openresty '^v1\.[0-9]+\.[0-9]+\.[0-9]+$')"
or_mt="$([ -n "$or_tag" ] && curl -fsSL "https://raw.githubusercontent.com/openresty/openresty/$or_tag/util/mirror-tarballs" 2>/dev/null)"
if [ -z "$or_mt" ]; then
  echo "  OpenResty bundle: cannot read util/mirror-tarballs of ${or_tag:-the latest tag}"
else
  python3 -c '
import re, sys
or_tag, mt, ours = sys.argv[1], open(sys.argv[2]).read(), open(sys.argv[3]).read()
bundle = {}  # repo name -> version, from "ver=X" followed by the download line naming the repo
for m in re.finditer(r"^ver=(\S+)\n[^\n]*?(?:github\.com/[\w.-]+/|/)([\w.-]+?)(?:/(?:tarball|archive)|-\$ver)", mt, re.M):
    bundle.setdefault(m.group(2), m.group(1).strip("\"\x27"))
names = dict(w.split(":") for w in sys.argv[4].split())
def ver(v):  # "v0.10.32rc9" -> ((0, 10, 32), 9), a release above its candidates; None for another form
    m = re.fullmatch(r"v?(\d+(?:\.\d+)*)(?:rc(\d+))?", v)
    return m and (tuple(int(x) for x in m.group(1).split(".")), int(m.group(2)) if m.group(2) else 1 << 30)
same, ahead = [], []
for var, repo in names.items():
    m = re.search(rf"^export {var}=(\S+)", ours, re.M)
    pin = m and m.group(1)
    if pin and re.fullmatch(r"[0-9a-f]{40}", pin):   # a commit pin: compared as the newest tag it contains
        t = re.search(rf"^export {var}_TAG=(\S+)", ours, re.M)
        pin = t and t.group(1)
    want = bundle.get(repo)
    if not pin or not want:
        print(f"  OpenResty {or_tag} bundle: {repo}: we build {pin or chr(45)}, bundle {want or chr(45)}"); continue
    if pin.lstrip("v") == want.lstrip("v"): same.append(repo)
    elif ver(pin) and ver(want) and ver(pin) > ver(want): ahead.append(f"{repo} {pin} (bundle {want})")
    else: print(f"WARNING: OpenResty {or_tag} bundles {repo} {want} (we build {pin})")
newer = ("; newer here, reviewed in build.sh: " + ", ".join(ahead)) if ahead else ""
print(f"  OpenResty {or_tag} bundle: {len(same)} of {len(names)} modules as we build them{newer}")
' "$or_tag" <(echo "$or_mt") "$T/build.sh" "$OR_BUNDLE"
fi
dl="$(curl -fsSL https://nginx.org/en/download.html 2>/dev/null)"
stable="$(echo "$dl" | grep -oE 'Stable version.{0,400}' | grep -oE 'nginx-1\.[0-9]+\.[0-9]+' | head -1 | cut -d- -f2)"
mainline="$(echo "$dl" | grep -oE 'Mainline version.{0,400}' | grep -oE 'nginx-1\.[0-9]+\.[0-9]+' | head -1 | cut -d- -f2)"
nginx_v="$(pin NGINX_VERSION)"
if [ -z "$nginx_v" ]; then warn "build.sh pins no NGINX_VERSION"
elif [ -z "$stable" ] || [ -z "$mainline" ]; then echo "  nginx: $nginx_v (nginx.org download page not readable)"
elif [ "${nginx_v%.*}" = "${stable%.*}" ]; then check "nginx stable" "$nginx_v" "$stable"
elif [ "${nginx_v%.*}" = "${mainline%.*}" ]; then check "nginx mainline" "$nginx_v" "$mainline"
else warn "build.sh pins nginx $nginx_v, which is neither the stable ($stable) nor the mainline ($mainline) line any more"; fi
# nginx.org's security advisories against the pinned nginx: a newer release above can be a plain feature
# release; this names the CVE when ours is affected (as SUSE's nginx-cve-monitor, rancher/ingress-nginx
# PR #249, does from NVD for its pinned 1.27.1). An entry: title, "Severity: …", CVE links, "Not vulnerable:
# 1.31.10+, 1.30.8+", "Vulnerable: 1.21.4-1.31.9" (ranges, comma-separated). A version in a vulnerable range is
# still safe when a "Not vulnerable" X+ covers it: same major.minor and at least X, or at least the highest X.
adv="$(curl -fsSL https://nginx.org/en/security_advisories.html 2>/dev/null)"
if [ -z "$nginx_v" ]; then
  :
elif [ -z "$adv" ]; then
  warn "nginx security advisories: nginx.org not reachable, nginx $nginx_v not checked"
else
  echo "$adv" | python3 -c '
import html, re, sys
ver, label = sys.argv[1], sys.argv[2]
key = lambda v: tuple(int(x) for x in v.split("."))
v = key(ver)
items = re.findall(r"<li><p>(.*?)</p></li>", sys.stdin.read(), re.S)
hits, parsed = [], 0
for it in items:
    parts = [html.unescape(re.sub(r"<[^>]+>", "", p)).strip() for p in re.split(r"<br\s*/?>", it)]
    vuln = next((p.split(":", 1)[1] for p in parts if p.startswith("Vulnerable:")), None)
    safe = next((p.split(":", 1)[1] for p in parts if p.startswith("Not vulnerable:")), "")
    if vuln is None:
        continue
    parsed += 1
    ranges = [r.strip() for r in vuln.split(",") if re.fullmatch(r"\s*\d+(\.\d+)+(-\d+(\.\d+)+)?\s*", r)]
    in_range = any(key(r.split("-")[0]) <= v <= key(r.split("-")[-1]) for r in ranges)
    fixed = [key(s.strip().rstrip("+")) for s in safe.split(",") if re.fullmatch(r"\s*\d+(\.\d+)+\+\s*", s)]
    covered = any((f[:2] == v[:2] and v >= f) or (f == max(fixed) and v >= f) for f in fixed)
    if in_range and not covered:
        sev = next((p.split(":", 1)[1].strip() for p in parts if p.startswith("Severity:")), "?")
        cves = ", ".join(sorted(set(re.findall(r"CVE-\d{4}-\d+", it)))) or "no CVE"
        hits.append(f"WARNING: nginx {ver} ({label}) is affected by {cves}: {parts[0]} (severity {sev}; not vulnerable: {safe.strip() or chr(45)})")
for h in hits:
    print(h)
if not parsed:
    print("WARNING: nginx security advisories: no entry parsed from nginx.org (page format changed?)")
elif not hits:
    print(f"  nginx security advisories: {ver} is affected by none of {parsed}")
' "$nginx_v" "build.sh"
fi

echo "==> Go"
go_ver="$(git -C "$REPO" show "$COMMIT:GOLANG_VERSION" 2>/dev/null | tr -d '[:space:]')"
go_rel="$(curl -fsSL 'https://go.dev/dl/?mode=json&include=all' 2>/dev/null)"
if [[ ! "$go_ver" =~ ^1\.[0-9]+\.[0-9]+$ ]]; then warn "GOLANG_VERSION of $SHORT is '$go_ver', not 1.x.y"
elif [ -z "$go_rel" ]; then
  # go.dev names Go's security point releases before the vulnerability database does: not reading it is a check
  # that did not run, not "nothing new" (as nginx.org's advisories above)
  warn "Go: go.dev's release list not readable, Go $go_ver not checked for a newer (security) patch release"
else
  read -r go_patch go_line < <(echo "$go_rel" | python3 -c '
import json, sys
minor = sys.argv[1]
key = lambda s: tuple(map(int, s.split(".")))
v = [r["version"][2:] + (".0" if r["version"].count(".") == 1 else "") for r in json.load(sys.stdin) if r["stable"]]
same = [x for x in v if x.startswith(minor + ".")]
print(max(same, key=key) if same else "-", max(v, key=key) if v else "-")' "${go_ver%.*}")
  # go.dev's release history says "includes security fixes to the A, B packages" for a security point release,
  # before (or without) an entry in the Go vulnerability database: named here, so a security release stands out
  if [ "${go_patch:--}" = - ]; then
    # include=all lists every Go release, so the line we build is always there: none means the list's format changed
    warn "Go: go.dev's release list names no Go ${go_ver%.*} release (format changed?), Go $go_ver not checked"
  elif [ -n "${go_patch#-}" ] && newer "$go_ver" "$go_patch"; then
    go_sec="$(curl -fsSL https://go.dev/doc/devel/release 2>/dev/null | python3 -c '
import html, re, sys
have, newest = sys.argv[1], sys.argv[2]
key = lambda v: tuple(int(x) for x in v.split("."))
text = re.sub(r"\s+", " ", html.unescape(re.sub(r"<[^>]+>", " ", sys.stdin.read())))
out = []
for m in re.finditer(r"go(\d+\.\d+\.\d+) \(released [^)]*\) includes security fixes to (.*?) packages?", text):
    v = m.group(1)
    if v.rsplit(".", 1)[0] == have.rsplit(".", 1)[0] and key(have) < key(v) <= key(newest):
        out.append(f"{v}: " + re.sub(r"\s*,", ",", re.sub(r"\s*,?\s*and\s+", ", ", m.group(2).replace("the ", ""))).strip(" ,"))
print("; ".join(sorted(set(out), key=lambda o: key(o.split(":")[0]))))' "$go_ver" "$go_patch" 2>/dev/null || true)"
    warn "Go ${go_ver%.*} $go_patch is out (we pin $go_ver)${go_sec:+; security fixes in $go_sec}"
  else
    check "Go ${go_ver%.*}" "$go_ver" "${go_patch#-}"
  fi
  if [ -n "${go_line#-}" ] && [ "${go_line%.*}" != "${go_ver%.*}" ] && newer "$go_ver" "$go_line"; then
    echo "  Go: newer line $go_line (we build $go_ver; no update needed)"
  fi
fi

# Every source the base build compiles in, by the exact commit we build, against OSV.dev's known
# vulnerabilities: Trivy sees none of them (built from source, no package metadata) — e.g. libmodsecurity's
# libinjection and Mbed TLS (ngx_brotli's brotli submodule is checked too, but gives headers only: the modules
# link Alpine's brotli-libs, which Trivy does see). Sources: the archives build.sh downloads
# (get_src); the git clones pinned by a variable (repository from its "Check for recent changes: <compare
# URL>" comment: libmodsecurity, CRS, opentelemetry-cpp-contrib) or at a commit (ngx_brotli), where a
# <VAR>_COMMIT replaces the tag's commit; then the git submodules the build fetches (clones followed by
# "git submodule"), recursively, from the commit's tree.
# A vulnerability is a WARNING unless OSV_ACCEPTED lists it (repository, ID or alias, why it does not apply,
# date) — assess it, then update the pin in build.sh or add it there. Newer release tags of sources nothing
# above checks are a note: build.sh pins them as the base release did, and a release alone is no reason to act.
OSV_ACCEPTED="
google/brotli CVE-2026-111497 decoder bug: brotli's decoder only; build.sh takes only headers from this submodule (the filter module links Alpine's libbrotlienc, scanned by Trivy). For the releases of v1.15.21; the submodule is at v1.2.1 since v1.15.22: remove once its first release is published — 2027-01-01
google/brotli CVE-2026-115946 the same decoder bug, in XS::libbrotli: brotli's decoder only; build.sh takes only headers from this submodule (the filter module links Alpine's libbrotlienc, scanned by Trivy). For the releases of v1.15.21; the submodule is at v1.2.1 since v1.15.22: remove once its first release is published — 2027-01-01
google/brotli CVE-2025-64508 decompression bomb: brotli's decoder only; build.sh takes only headers from this submodule (the filter module links Alpine's libbrotlienc, scanned by Trivy). For the releases of v1.15.21; the submodule is at v1.2.1 since v1.15.22: remove once its first release is published — 2027-01-01
open-telemetry/opentelemetry-cpp CVE-2026-44967 OTLP HTTP exporters only (attacker-controlled collector); nginx's otel module creates only the gRPC exporter (otel_ngx_module.so: OtlpGrpc symbols, no OtlpHttp) and is loaded only with OpenTelemetry enabled (off by default) — 2026-11-26
"
echo "==> compiled-in sources: known vulnerabilities (OSV.dev) of the commits we build"
srcs="$(python3 -c '
import re, subprocess, sys, tempfile, urllib.error, urllib.request
build, bundle = open(sys.argv[1]).read(), {w.split(":")[0] for w in sys.argv[2].split()}
checked = bundle | {"MODSECURITY_LIB_VERSION", "OWASP_MODSECURITY_CRS_VERSION"}   # releases checked above
hexsha = lambda r: re.fullmatch(r"[0-9a-f]{40}", r or "")
def commit_of(repo, ref):
    if hexsha(ref): return ref
    out = subprocess.run(["git", "ls-remote", f"https://github.com/{repo}", f"refs/tags/{ref}", f"refs/tags/{ref}^{{}}"],
                         capture_output=True, text=True, timeout=60).stdout.split("\n")
    peeled = [l.split()[0] for l in out if l.endswith("^{}")]
    plain = [l.split()[0] for l in out if l.strip()]
    return (peeled or plain or [""])[0]
srcs = []   # repo, what, ref, commit, checked-above
build_var = dict(re.findall(r"^export (\w+)=(\S+)", build, re.M))
def add(repo, var):
    ref = build_var.get(var, "")
    c = build_var.get(re.sub(r"_VERSION$", "", var) + "_COMMIT") or commit_of(repo, ref)
    srcs.append((repo, var, ref, c, var in checked))
# archives (get_src): the download URLs of build.sh
url = r"https://github\.com/([\w.-]+/[\w.-]+)/archive/\$\{?(\w+)\}?\.tar\.gz"
for repo, var in dict.fromkeys(re.findall(url, build)): add(repo, var)
# git clones pinned by a variable (libmodsecurity, CRS, otel-cpp-contrib): the repository of its compare URL,
# if build.sh uses the variable at all (an exported variable no download uses is not a source)
archive_vars = {v for _, v in re.findall(url, build)}
for m in re.finditer(r"^# Check for recent changes: https://github\.com/([\w.-]+/[\w.-]+)/compare/\S+\n(?:#[^\n]*\n)*export (\w+)=", build, re.M):
    used = re.search(r"\$\{?" + m.group(2) + r"\b", build)
    if m.group(2) not in archive_vars and used: add(m.group(1), m.group(2))
for m in re.finditer(r"^git clone [^\n]*?https://github\.com/([\w.-]+/[\w.-]+?)(?:\.git)?(?:[ \t][^\n]*)?\n(?:[^\n]*\n){0,2}?git reset --hard ([0-9a-f]{40})$", build, re.M):
    srcs.append((m.group(1), "git clone", m.group(2), m.group(2), False))
with_subs = set(re.findall(r"^git clone [^\n]*?https://github\.com/([\w.-]+/[\w.-]+?)(?:\.git)?(?:[ \t][^\n]*)?\n(?:[^\n]*\n){0,6}?git submodule", build, re.M))
def submodules(repo, sha, depth=0):
    # gitlinks of the commit (tree only, no blobs) and their URLs from .gitmodules; unreadable: a row without commit
    unresolved = [(repo, f"submodules of {repo}", sha[:12], "", True)]
    try:
        gm = urllib.request.urlopen(f"https://raw.githubusercontent.com/{repo}/{sha}/.gitmodules", timeout=30).read().decode()
    except urllib.error.HTTPError as e:
        return [] if e.code == 404 else unresolved
    except Exception:
        return unresolved
    urls = dict(re.findall(r"path\s*=\s*(\S+)\s*\n\s*url\s*=\s*(\S+)", gm))
    with tempfile.TemporaryDirectory() as d:
        g = lambda *a: subprocess.run(["git", "-C", d, *a], capture_output=True, text=True, timeout=300)
        g("init", "-q"); g("fetch", "-q", "--depth=1", "--filter=blob:none", f"https://github.com/{repo}", sha)
        links = re.findall(r"^160000 commit ([0-9a-f]{40})\t(.+)$", g("ls-tree", "-r", sha).stdout, re.M)
    if not links: return unresolved   # .gitmodules but no tree: the fetch failed
    out = []
    for c, path in links:
        u = re.sub(r"\.git$", "", urls.get(path, "").replace("git@github.com:", "https://github.com/"))
        m = re.fullmatch(r"https://github\.com/([\w.-]+/[\w.-]+)", u)
        if not m:
            out.append((u or path, f"submodule {repo}:{path}", c[:12], "", True)); continue
        out.append((m.group(1), f"submodule {repo}:{path}", c, c, True))
        if depth < 3: out += submodules(m.group(1), c, depth + 1)
    return out
for repo, what, ref, c, chk in list(srcs):
    if repo in with_subs and c: srcs += submodules(repo, c)
# a submodule build.sh moves to another commit after "git submodule update": that commit is what we build
moved = {"owasp-modsecurity/ModSecurity:others/libinjection": "MODSECURITY_LIBINJECTION_COMMIT"}
for i, (repo, what, ref, c, chk) in enumerate(srcs):
    var = moved.get(what.removeprefix("submodule "))
    if var and build_var.get(var):
        srcs[i] = (repo, f"{what} (moved by build.sh: {var})", build_var[var], build_var[var], chk)
for s in srcs: print("\t".join([s[0], s[1], s[2] or "-", s[3] or "-", "1" if s[4] else "0"]))   # "-": tab is whitespace to read
' "$T/build.sh" "$OR_BUNDLE")"
while IFS=$'\t' read -r repo what ref c chk; do
  [ -n "$repo" ] || continue
  if [ "$c" = - ]; then warn "$repo ($what $ref): commit not resolved, not checked against OSV.dev"; continue; fi
  [ "$chk" = 0 ] || continue
  if [[ "$ref" =~ ^[0-9a-f]{40}$ ]]; then echo "  $repo: commit ${ref:0:12} ($what)"
  else
    n="$(newest_tag "https://github.com/$repo" "$ref")"
    if [ -n "$n" ] && [ "$n" != "$ref" ]; then echo "  $repo: $n is out (build.sh pins $ref; a note, see the OSV check)"
    else echo "  $repo: $ref is current"; fi
  fi
done <<<"$srcs"
echo "$srcs" | python3 -c '
import json, re, sys, urllib.request
acc = {}
for line in sys.argv[1].strip().splitlines():
    repo, vid, why = line.split(" ", 2); acc[(repo, vid)] = why
rows = [l.split("\t") for l in sys.stdin.read().splitlines() if l.strip()]
rows = [r for r in rows if len(r) == 5 and re.fullmatch(r"[0-9a-f]{40}", r[3])]
def post(url, body):
    req = urllib.request.Request(url, json.dumps(body).encode(), {"Content-Type": "application/json"})
    return json.load(urllib.request.urlopen(req, timeout=60))
try:
    res = post("https://api.osv.dev/v1/querybatch", {"queries": [{"commit": r[3]} for r in rows]})["results"]
    details = {}
    for r in res:
        for v in r.get("vulns") or []:
            vid = v["id"]
            if vid not in details:
                details[vid] = json.load(urllib.request.urlopen("https://api.osv.dev/v1/vulns/" + vid, timeout=60))
except Exception as e:
    print(f"WARNING: OSV.dev not reachable ({e}): {len(rows)} compiled-in commits not checked"); sys.exit(0)
hits = accepted = 0
for (repo, what, ref, c, _), r in zip(rows, res):
    seen = set()
    for v in r.get("vulns") or []:
        d = details[v["id"]]; ids = {d["id"], *d.get("aliases", [])}
        if ids & seen: continue
        seen |= ids
        name = sorted(ids, key=lambda i: (not i.startswith("CVE-"), i))[0]
        why = next((acc[(repo, i)] for i in ids if (repo, i) in acc), None)
        if why:
            accepted += 1; print(f"  {repo} {ref[:12]}: {name} accepted: {why}")
        else:
            hits += 1
            text = (d.get("summary") or d.get("details") or "")[:160].strip(); oid = d["id"]
            print(f"WARNING: {repo} {ref[:12]} ({what}, commit {c[:12]}) has {name}: {text} (OSV.dev {oid}; assess it, then update the pin or add it to OSV_ACCEPTED)")
print(f"  OSV.dev: {len(rows)} commits checked, {hits} open, {accepted} accepted")
' "$OSV_ACCEPTED"

# Fixes that reach no vulnerability feed (OSV.dev, the Go vulndb, NVD) in time, or never: GitHub repository
# advisories (libinjection's GHSA-r97g-xfh2-h3jj has no CVE and is not in OSV), and OpenResty's untagged
# fixes on its masters. Triage by the fix's code path, not the advisory's title; record the verdict below.
# A repository advisory whose vulnerable range covers the version we build is a WARNING unless ADV_ACCEPTED
# lists it (repository, GHSA, why it does not apply, date). An OpenResty master commit after our pin whose
# subject reads like a fix is a WARNING unless REVIEWED_COMMITS lists it (repository, commit, verdict, date):
# take it (a commit pin, <VAR>_TAG) or note why not.
ADV_ACCEPTED="
owasp-modsecurity/ModSecurity GHSA-qrjc-3jpc-3h2g t:hexDecode overflow on a one-character value: fixed in v3.0.15 (352b7056, \"Fix buffer overflow in hex_decode.cc\"), so in our v3.0.17; the advisory still says all versions — 2026-12-09
owasp-modsecurity/ModSecurity GHSA-5pww-8rfg-9crf multipart filename* (RFC 2231) not inspected, no fix in ModSecurity or CRS 4.31: the image's rule 449001 (images/nginx/rootfs/xbp/modsecurity/REQUEST-922-MULTIPART-ATTACK-XBP-FILENAME-STAR.conf) blocks a part with filename* wherever the CRS runs; remove both when ModSecurity or CRS inspects it — 2026-12-10
owasp-modsecurity/ModSecurity GHSA-2vqc-36qp-ccmw libcurl hostname verification in HttpsClient::download: used only by SecRemoteRules and the *FromFile operators with an https URL; neither the image's ModSecurity configuration nor CRS uses them (a modsecurity-snippet could: a Critical-risk annotation) — 2026-12-09
"
# packages of a repository's advisories that are other products than the one we build: ModSecurity's v2 is
# the Apache module mod_security2 (its ranges such as >= 2.9.8 would cover 3.0.17 by number alone)
ADV_OTHER_PRODUCTS="
owasp-modsecurity/ModSecurity mod_security2
"
REVIEWED_COMMITS="
openresty/lua-nginx-module f4183362baaa not taken: \"stricter security guards\" adds a NULL check of the request pointer to the FFI entry points of the ssl and proxy_ssl hooks; a call with a request behaves as before, lua-resty-core checks for a request before every such call, and only Lua that calls the C functions itself could pass none; it comes with the next lua-nginx-module release — 2026-12-12
openresty/lua-nginx-module e19743f3e53b not taken: \"clean up abandoned Lua contexts across redirects and errors\" fixes Lua that waits (ngx.req.read_body, a cosocket, a light thread, a semaphore, ngx.location.capture) while nginx rejects the request body (413, 400) or an output filter finalizes or redirects the request; our Lua waits during a request only in the auth-keepalive external auth (ngx.location.capture without a body, finished before its ngx.exit), and its one ngx.req.read_body is the configuration endpoint on a unix socket with client-certificate TLS, which only the controller reaches; it comes with the next lua-nginx-module release — 2026-12-16
openresty/stream-lua-nginx-module b2dad1333cad not taken: \"stricter security guards\" (the stream twin of lua-nginx-module f4183362baaa) adds NULL checks of the request, session and upstream to the FFI entry points of the stream ssl_certby, ssl_client_helloby, proxy_ssl_certby and proxy_ssl_verifyby phases; our stream block runs none of them (init, preread, balancer and content only), a call from one of them behaves as before, and it comes with the next stream-lua-nginx-module release — 2026-12-20
openresty/stream-lua-nginx-module 069e61dbaa24 not taken: \"shdict:ttl() could return 0 or not found right after a key expired\" fixes only the stream shdict's ttl(); our Lua never calls :ttl( (it uses get, set and delete); it comes with the next stream-lua-nginx-module release — 2026-12-19
"
echo "==> fixes the vulnerability feeds miss: repository advisories, OpenResty masters"
# repository -> the version we build: a build.sh tag (a commit pin counts as its <VAR>_TAG), else the tag of the
# submodule commit (the OSV list above), else none
adv_repos="owasp-modsecurity/ModSecurity:$(tagpin MODSECURITY_LIB_VERSION)
owasp-modsecurity/ModSecurity-nginx:$(tagpin MODSECURITY_VERSION)
coreruleset/coreruleset:$(tagpin OWASP_MODSECURITY_CRS_VERSION)
libinjection/libinjection:$(pin MODSECURITY_LIBINJECTION_TAG)
Mbed-TLS/mbedtls:
openresty/lua-nginx-module:$(tagpin LUA_NGX_VERSION)
openresty/stream-lua-nginx-module:$(tagpin LUA_STREAM_NGX_VERSION)
openresty/lua-resty-core:$(tagpin LUA_RESTY_CORE)
openresty/luajit2:$(tagpin LUAJIT_VERSION)
openresty/openresty:${or_tag:-}"
masters="openresty/lua-nginx-module:LUA_NGX_VERSION:master openresty/stream-lua-nginx-module:LUA_STREAM_NGX_VERSION:master
openresty/lua-resty-core:LUA_RESTY_CORE:master openresty/luajit2:LUAJIT_VERSION:v2.1-agentzh"
master_pins=""
for m in $masters; do IFS=: read -r repo var branch <<<"$m"; master_pins+="$repo $(pin "$var") $branch"$'\n'; done
ADV_ACCEPTED="$ADV_ACCEPTED" ADV_OTHER_PRODUCTS="$ADV_OTHER_PRODUCTS" REVIEWED_COMMITS="$REVIEWED_COMMITS" python3 -c '
import json, os, re, subprocess, sys, urllib.error, urllib.request
adv_repos, master_pins, srcs = sys.argv[1], sys.argv[2], sys.argv[3]
token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN")
def api(path):
    req = urllib.request.Request("https://api.github.com/" + path, headers={"Accept": "application/vnd.github+json"})
    if token: req.add_header("Authorization", "Bearer " + token)
    return json.load(urllib.request.urlopen(req, timeout=30))
accepted = {tuple(l.split()[:2]) for l in os.environ["ADV_ACCEPTED"].splitlines() if l.strip()}
reviewed = {tuple(l.split()[:2]) for l in os.environ["REVIEWED_COMMITS"].splitlines() if l.strip()}
other = {(l.split()[0], l.split()[1].lower()) for l in os.environ["ADV_OTHER_PRODUCTS"].splitlines() if len(l.split()) >= 2}
def key(v):   # v1.2.3, 0.10.32rc8, 2.1-20261117 -> comparable; an rc ranks below its release
    m = re.fullmatch(r"v?(\d+(?:\.\d+)*)(?:-(\d{8}))?(?:-?rc(\d+))?", v.strip())
    return m and (tuple(map(int, m.group(1).split("."))), int(m.group(2) or 0), int(m.group(3) or 10**9))
def affected(version, rng):   # ">= 3.0.0, < 3.0.13", "<= 4.0.2", "3.0.5 - 3.0.16", "all versions": None when unreadable
    v, ok, rng = key(version), True, (rng or "").strip()
    if re.fullmatch(r"(?i)all versions?", rng): return True
    rng = re.sub(r"(?i)\s+and\s+", ",", rng)
    rng = re.sub(r"^\s*(\S+)\s+-\s+(\S+)\s*$", r">= \1, <= \2", rng)
    for part in [p.strip() for p in rng.split(",") if p.strip()]:
        m = re.fullmatch(r"(<=|>=|<|>|=)?\s*(\S+)", part); b = m and key(m.group(2))
        if not v or not b: return None
        op = m.group(1) or "="
        ok = ok and {"<": v < b, "<=": v <= b, ">": v > b, ">=": v >= b, "=": v == b}[op]
    return ok if rng and rng.strip() else None
sub = {}   # repository -> commit, from the OSV list (submodules: libinjection, Mbed TLS)
for line in srcs.splitlines():
    f = line.split("\t")
    if len(f) >= 4 and f[3] not in ("", "-"): sub.setdefault(f[0], f[3])
def tag_of(repo, commit):
    out = subprocess.run(["git", "ls-remote", "--tags", f"https://github.com/{repo}"], capture_output=True, text=True, timeout=60).stdout
    tags = [l.split("\t")[1].removeprefix("refs/tags/").removesuffix("^{}") for l in out.splitlines() if l.startswith(commit)]
    return sorted(tags, key=lambda t: key(t) or ((0,), 0, 0))[-1] if tags else ""
for line in adv_repos.splitlines():
    repo, _, version = line.partition(":")
    if not version and repo in sub: version = tag_of(repo, sub[repo])
    try:
        advs = api(f"repos/{repo}/security-advisories?state=published&per_page=100")
    except Exception as e:
        print(f"WARNING: {repo}: repository advisories not readable ({e})"); continue
    if not version:
        print(f"WARNING: {repo}: the version we build is unknown; {len(advs)} published advisories not checked"); continue
    hits = 0
    for a in advs:
        vulns = [x for x in a.get("vulnerabilities") or [] if (repo, ((x.get("package") or {}).get("name") or "").lower()) not in other]
        if a.get("vulnerabilities") and not vulns: continue   # another product of the repository
        ranges = [x.get("vulnerable_version_range") for x in vulns]
        verdicts = [affected(version, r) for r in ranges]
        if not any(verdicts) and None not in verdicts and verdicts: continue
        gid, sev, cve, summ = a["ghsa_id"], a.get("severity") or "?", a.get("cve_id") or "no CVE", (a.get("summary") or "")[:150]
        if (repo, gid) in accepted: print(f"  {repo} {version}: {gid} accepted (ADV_ACCEPTED)"); continue
        hits += 1
        why = "affected" if any(verdicts) else "range not readable (" + "; ".join(str(r) for r in ranges) + ")"
        patched = ", ".join(x.get("patched_versions") or "-" for x in vulns) or "-"
        print(f"WARNING: {repo} {version}: {gid} ({sev}, {cve}): {why}; patched: {patched}: {summ}")
    if not hits: print(f"  {repo} {version}: none of {len(advs)} published advisories applies")
fixy = re.compile(r"bugfix:|security|use[- ]after[- ]free|overflow|out[- ]of[- ]bounds|forged|leak|crash|double free|null pointer|CVE-", re.I)
for line in master_pins.splitlines():
    if not line.strip(): continue
    repo, pin_, branch = line.split()
    shown = pin_[:12] if re.fullmatch(r"[0-9a-f]{40}", pin_) else pin_
    try:
        cmp = api(f"repos/{repo}/compare/{pin_}...{branch}")
    except Exception as e:
        print(f"WARNING: {repo}: {shown}...{branch} not comparable ({e})"); continue
    fixes = [c for c in cmp.get("commits", []) if fixy.search(c["commit"]["message"].split("\n")[0])]
    new = [c for c in fixes if (repo, c["sha"][:12]) not in reviewed and (repo, c["sha"]) not in reviewed]
    for c in new:
        sha, subj = c["sha"][:12], c["commit"]["message"].splitlines()[0][:120]
        print(f"WARNING: {repo}: {sha} on {branch} after our pin {shown}: {subj} (not in a release: take it or record why not in REVIEWED_COMMITS)")
    ahead = cmp.get("ahead_by", "?")
    print(f"  {repo}: {ahead} commits on {branch} after {shown}, {len(fixes)} read like fixes, {len(fixes) - len(new)} reviewed")
' "$adv_repos" "$master_pins" "$srcs"
# information only (no WARNING): what nginx's own channels show before nginx.org's advisories page does
info_nginx="$(curl -fsSL https://api.github.com/repos/nginx/nginx/releases/latest 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin).get("tag_name",""))' 2>/dev/null || true)"
# F5's release branches get a new nginx first (2026-12-09: release-5.8 about 4 h before nginx.org, main 18 h after):
# the highest NGINX_OSS_VERSION of main, the newest release-X.Y branch and the LTS branches
f5_branches="main $(git ls-remote --heads https://github.com/nginx/kubernetes-ingress.git 'refs/heads/release-*' 2>/dev/null |
  sed 's#.*refs/heads/##' | grep -E '^release-([0-9]+\.[0-9]+|[0-9]+-lts)$' | sort -V |
  awk '/-lts$/ {print; next} {last = $0} END {if (last != "") print last}' || true)"
info_f5="$(for b in $f5_branches; do
  v="$(curl -fsSL "https://raw.githubusercontent.com/nginx/kubernetes-ingress/$b/Makefile" 2>/dev/null |
    sed -n 's/^NGINX_OSS_VERSION[^=]*=[[:space:]]*//p' | head -1)"
  [ -z "$v" ] || echo "$v ($b)"
done | sort -V | tail -1)"
info_free="$(curl -fsSL https://freenginx.org/en/security_advisories.html 2>/dev/null | python3 -c '
import html, re, sys
items = re.findall(r"<li>\s*<p>(.*?)</p>", sys.stdin.read(), re.S)
print(re.sub(r"\s+", " ", html.unescape(re.sub(r"<[^>]+>", " ", items[0]))).strip()[:140] if items else "")' 2>/dev/null || true)"
echo "  info: nginx/nginx latest GitHub release ${info_nginx:-unknown}; F5 NIC builds nginx ${info_f5:-unknown} (the highest NGINX_OSS_VERSION of main and its release branches); freenginx's newest advisory: ${info_free:-unknown}"

# Alpine's architectures are built by separate hosts; when one stalls, its repository stops getting fixes (2026-12-15:
# aarch64 froze while x86_64 went on, so arm64 builds kept busybox 1.38.0-r9 past four CVE fixes). The build reports
# such findings as waiting for Alpine, not failed; this says how long they have been waiting.
echo "==> Alpine's repositories: the architectures we build are current"
alp="$(git -C "$REPO" show "$COMMIT:images/nginx/rootfs/Dockerfile" 2>/dev/null |
  sed -n 's/^FROM alpine:\([0-9]\{1,\}\.[0-9]\{1,\}\)\..*/\1/p' | head -1)"
apkindex_date() { # Alpine branch, architecture -> Last-Modified of main's APKINDEX (empty when unreadable)
  curl -fsSI "https://dl-cdn.alpinelinux.org/alpine/v$1/main/$2/APKINDEX.tar.gz" 2>/dev/null | tr -d '\r' |
    sed -n 's/^[Ll]ast-[Mm]odified: //p' | head -1
}
if [ -z "$alp" ]; then
  warn "Alpine: no alpine:X.Y base in images/nginx/rootfs/Dockerfile, its repositories were not checked"
else
  x86="$(apkindex_date "$alp" x86_64)"; arm="$(apkindex_date "$alp" aarch64)"
  if ! xs="$(date -u -d "$x86" +%s 2>/dev/null)" || ! as="$(date -u -d "$arm" +%s 2>/dev/null)" || [ -z "$x86" ] || [ -z "$arm" ]; then
    warn "Alpine v$alp: cannot read the dates of main/APKINDEX (x86_64 '$x86', aarch64 '$arm'), the architectures were not compared"
  else
    lag=$(( (xs - as) / 3600 ))
    if [ "$lag" -gt 48 ]; then
      # the warning names only aarch64's last update, the same every day of the stall: the daily check tracks
      # warnings by their text (track-findings.sh), and one with the growing hours would be "new" each day and
      # drop the tracking issue's acknowledgement each day; the hours go to the log
      warn "Alpine v$alp: the aarch64 repository has had no update since $arm while x86_64 went on (more than 48 h behind): arm64 images cannot get the fixes published since"
      echo "  Alpine v$alp main: aarch64 is $lag h behind x86_64 (main/APKINDEX of $arm vs $x86)"
    else
      echo "  Alpine v$alp main: aarch64 is $lag h behind x86_64 (alert above 48 h)"
    fi
  fi
fi

# images/nginx/rootfs/xbp/apk-overrides: the packages one architecture takes from Alpine edge while its v3.25 builder
# lags; a line can go (and must, so that the architecture follows v3.25 again) once v3.25 has its version or newer
ovr="$(git -C "$REPO" show "$COMMIT:images/nginx/rootfs/xbp/apk-overrides" 2>/dev/null || true)"
if [ -n "$ovr" ] && [ -n "$alp" ]; then
  echo "==> Alpine edge overrides (images/nginx/rootfs/xbp/apk-overrides): still needed"
  while read -r a name ver _; do
    case "$a" in ''|'#'*) continue ;; amd64) apkarch=x86_64 ;; arm64) apkarch=aarch64 ;;
      *) warn "Alpine edge override for $a: no such architecture"; continue ;; esac
    idx="$T/apkindex-$alp-$apkarch"
    [ -s "$idx" ] || curl -fsSL "https://dl-cdn.alpinelinux.org/alpine/v$alp/main/$apkarch/APKINDEX.tar.gz" 2>/dev/null |
      tar -xzO APKINDEX > "$idx" 2>/dev/null || true
    have="$(awk -v p="P:$name" '$0 == p { f = 1 } f && /^V:/ { print substr($0, 3); exit }' "$idx" 2>/dev/null)"
    if [ -z "$have" ]; then
      warn "Alpine edge override $a $name $ver: v$alp/main/$apkarch has no $name (index unreadable?), not compared"
      continue
    fi
    # Alpine versions as apk orders these: the dotted version, then the -rN release
    if python3 -I -c 'import re, sys
def key(v):
    m = re.fullmatch(r"([0-9]+(?:\.[0-9]+)*)(?:_[a-z]+[0-9]*)?-r([0-9]+)", v)
    if not m: sys.exit(2)
    return [int(x) for x in m.group(1).split(".")], int(m.group(2))
sys.exit(0 if key(sys.argv[1]) >= key(sys.argv[2]) else 1)' "$have" "$ver"; then
      warn "Alpine edge override $a $name $ver can go: v$alp/main/$apkarch has $name $have (remove its line from images/nginx/rootfs/xbp/apk-overrides)"
    else
      echo "  $a $name: v$alp/main/$apkarch has $have, the override $ver is still needed"
    fi
  done <<< "$ovr"
fi

echo "==> watched changes (a WARNING says what to check; remove the entry once assessed)"
# Pull requests whose merge needs an assessment here: "<owner>/<repo>#<number> what to check". Open: an info
# line; merged or closed: a WARNING.
WATCH_PRS="
nginx/nginx#2101 X-Accel-Redirect with \"%\" on an empty URI: whether our patch series or the auth-url and X-Accel paths need it
nginx/nginx#1679 the least_time decay shift clamped (issue #1675): drop the shift-exponent lines of images/nginx/tests/ubsan.supp once our nginx has it
nginx/nginx#1724 HTTP/2 upstream retry after GOAWAY (issue #1431) = our nginx patch 43: drop it once our nginx has the merged fix, or compare what nginx merged or why it closed the PR
nginx/nginx#2093 HTTP/2 upstream frames for a closed stream = our nginx patch 44, with its tests images/nginx/tests/t/*_closed_stream.t (nginx-tests PR #216): drop them once our nginx has the merged fix, or compare what nginx merged or why it closed the PR
"
# Pins that must not move past a version before something is checked: "<build.sh variable> <version> what".
# At or below the version: an info line; past it: a WARNING.
WATCH_PINS="
LUA_RESTY_HTTP v0.17.2 lua-resty-http v0.18.0 rejects POSTs without a body: the OCSP requests of certificate.lua must send one
"
watch_pins=""
while read -r var ver what; do [ -n "$var" ] && watch_pins+="$var $(pin "$var") $ver $what"$'\n'; done <<<"$WATCH_PINS"
WATCH_PRS="$WATCH_PRS" python3 -c '
import json, os, re, sys, urllib.request
token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN")
def api(path):
    req = urllib.request.Request("https://api.github.com/" + path, headers={"Accept": "application/vnd.github+json"})
    if token: req.add_header("Authorization", "Bearer " + token)
    return json.load(urllib.request.urlopen(req, timeout=30))
def key(v):
    m = re.fullmatch(r"v?(\d+(?:\.\d+)*)", v.strip())
    return m and tuple(map(int, m.group(1).split(".")))
for line in os.environ["WATCH_PRS"].splitlines():
    if not line.strip(): continue
    ref, what = line.split(None, 1)
    repo, num = ref.split("#")
    try:
        pr = api(f"repos/{repo}/pulls/{num}")
    except Exception as e:
        print(f"WARNING: {ref} not readable ({e}): {what}"); continue
    merged, title, state = pr.get("merged_at") or "", pr.get("title", ""), pr.get("state")
    if merged:
        print(f"WARNING: {ref} was merged {merged[:10]} ({title}): check {what}")
    elif state == "closed":
        print(f"WARNING: {ref} was closed without a merge ({title}): drop it from WATCH_PRS")
    else:
        print(f"  watch: {ref} open: {what}")
for line in sys.argv[1].splitlines():
    if not line.strip(): continue
    var, have, ver, what = line.split(None, 3)
    h, v = key(have), key(ver)
    if not h or not v:
        print(f"WARNING: {var} is {have}, not comparable with the watched {ver}: {what}")
    elif h > v:
        print(f"WARNING: {var} is {have}, past {ver}: {what}")
    else:
        print(f"  watch: {var} {have} (at most {ver} until checked: {what})")
' "$watch_pins"

# Angie (webserver-llc/angie, an nginx fork) labels fixes "**Security**" in its release notes, sometimes before nginx
# fixes the same code: Angie 1.12.7 (2026-12-16) shipped the SSL-shutdown connection-reuse fix that nginx master took
# as bf52e2adfa on 2026-12-29. An entry "ported from nginx" is nginx's own (its advisories are checked above); every
# other one of a release after ANGIE_REVIEWED is a WARNING until it is checked against nginx master and our build and
# ANGIE_REVIEWED moves to that release.
ANGIE_REVIEWED=Angie-1.12.8
echo "==> Angie's security fixes that are not from nginx (releases after $ANGIE_REVIEWED)"
python3 -c '
import json, os, re, sys, urllib.request
token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN")
req = urllib.request.Request("https://api.github.com/repos/webserver-llc/angie/releases?per_page=20",
                             headers={"Accept": "application/vnd.github+json"})
if token: req.add_header("Authorization", "Bearer " + token)
try:
    releases = json.load(urllib.request.urlopen(req, timeout=30))
except Exception as e:
    print(f"WARNING: Angie releases not readable ({e}): its security fixes were not checked"); sys.exit(0)
def key(tag): return tuple(int(x) for x in re.findall(r"\d+", tag))
reviewed, newest, n = key(sys.argv[1]), "", 0
for r in releases:
    tag = r.get("tag_name", "")
    if r.get("draft") or r.get("prerelease") or not tag.startswith("Angie-"): continue
    newest = max(newest, tag, key=lambda t: key(t) if t else ())
    if key(tag) <= reviewed: continue
    for line in (r.get("body") or "").splitlines():
        if line.startswith("**Security**") and "ported from nginx" not in line:
            text = re.sub(r"\[([^\]]+)\]\([^)]*\)", r"\1", line.split(":", 1)[-1]).strip()
            print(f"WARNING: {tag}: a security fix not from nginx, check it against nginx master and our build: {text[:180]}")
            n += 1
shown = newest or "unknown"
print(f"  Angie: newest release {shown}, {n} security fix(es) not from nginx after {sys.argv[1]}")
' "$ANGIE_REVIEWED"

echo "==> digest-pinned images (tag moved to a new digest, or a newer version is out)"
# Every NAME:TAG@sha256 in the commit's tooling, workflows and Dockerfiles (distribution/go-image is the
# golang build image). A moved tag means the publisher rebuilt it (usually OS fixes): update the digest in
# the same change as any re-test. Like F5's update-docker-sha, but a report.
digest_of() { { docker buildx imagetools inspect "$1" 2>/dev/null || true; } | awk '$1=="Digest:" && d=="" {d=$2} END {print d}'; }
hub_tags() { # docker hub repo, current tag -> recent stable tags of the same form (x.y.z / vx.y.z)
  local re='^[0-9]+\.[0-9]+\.[0-9]+$'; [[ "$2" == v* ]] && re='^v[0-9]+\.[0-9]+\.[0-9]+$'
  curl -fsS "https://hub.docker.com/v2/repositories/$1/tags?page_size=100&ordering=last_updated" 2>/dev/null |
    python3 -c 'import json,sys;[print(t["name"]) for t in json.load(sys.stdin).get("results",[])]' 2>/dev/null |
    grep -E "$re" | sort -V
}
ghcr_tags() { # ghcr.io repository (without the host), current tag -> its stable tags of the same form, anonymously
  local re='^[0-9]+\.[0-9]+\.[0-9]+$'; [[ "$2" == v* ]] && re='^v[0-9]+\.[0-9]+\.[0-9]+$'
  python3 -I - "$1" 2>/dev/null <<'PY' | grep -E "$re" | sort -V
import json, re, sys, urllib.request
repo = sys.argv[1]
with urllib.request.urlopen(f"https://ghcr.io/token?scope=repository:{repo}:pull", timeout=30) as r:
    auth = {"Authorization": "Bearer " + json.load(r)["token"]}
url, pages = f"https://ghcr.io/v2/{repo}/tags/list?n=1000", 0
while url and pages < 50:   # the OCI tag list, page by page (Link: <...>; rel="next")
    with urllib.request.urlopen(urllib.request.Request(url, headers=auth), timeout=30) as r:
        print("\n".join(json.load(r).get("tags") or []))
        m = re.search(r'<([^>]+)>;\s*rel="next"', r.headers.get("Link", ""))
    url, pages = ("https://ghcr.io" + m.group(1)) if m else None, pages + 1
PY
}
# The name starts with a letter or digit: in "${NODE_IMAGE:-kindest/node:…@sha256:…}" (smoke/kind-smoke.sh) the
# default's "-" is no part of it.
{ git -C "$REPO" grep -hoE '[a-z0-9][a-z0-9./_-]*:[A-Za-z0-9._-]+@sha256:[0-9a-f]{64}' "$COMMIT" -- \
    distribution .github images/nginx/rootfs/Dockerfile images/kube-webhook-certgen/rootfs/Dockerfile 2>/dev/null
} | sort -u | while read -r ref; do
  img="${ref%@*}"; pinned="${ref#*@}"; now="$(digest_of "$img")"
  if [ -z "$now" ]; then echo "  $img: cannot resolve (registry unreachable?)"
  elif [ "$now" != "$pinned" ]; then warn "$img was rebuilt: pinned ${pinned:7:12}, the tag is now at ${now:7:12}"
  else echo "  $img: digest current"; fi
  repo="${img%:*}"; tag="${img##*:}"
  case "$repo" in   # Docker Hub and ghcr.io (Trivy, zizmor, luacheck, albedo); other registries only the digest
    ghcr.io/*) lookup=ghcr_tags; repo="${repo#ghcr.io/}" ;;
    *.*/*) continue ;;
    */*) lookup=hub_tags ;;
    *) lookup=hub_tags; repo="library/$repo" ;;
  esac
  [[ "$tag" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+ ]] || continue
  # A patch release of the pinned line is a warning; a new minor/major line only a note (helm 4, Go
  # 1.27: we decide when to move).
  base_tag="${tag%%-*}"; tags="$("$lookup" "$repo" "$base_tag")"
  patch="$(echo "$tags" | grep -F "${base_tag%.*}." | tail -1)"; line="$(echo "$tags" | tail -1)"
  if newer "$base_tag" "$patch"; then warn "${img%:*} $patch is out (we pin $base_tag)"; fi
  if [ "$line" != "$patch" ] && newer "$base_tag" "$line"; then echo "  ${img%:*}: newer line $line (we pin $base_tag; no update needed)"; fi
done

exit
}
