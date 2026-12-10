#!/usr/bin/env bash
# The controller image as intended, beyond "it works" (Kong's explain_manifest): its nginx configured exactly
# with the flags and modules of the commit's build.sh, hardened, linked against OpenSSL 3, running as
# www-data (UID 101), with file capabilities on exactly the three binaries that need them and no setuid,
# setgid or world-writable file. A flag dropped or added in build.sh without intent, a module that went
# missing, or a capability or permission that crept in, fails the build here.
#
#   distribution/image-manifest.sh IMAGE BUILD_SH ARCH
#     IMAGE     the controller image (local, as docker knows it)
#     BUILD_SH  images/nginx/rootfs/build.sh of the commit the image was built from
#     ARCH      amd64 or arm64 (build.sh adds --with-file-aio on amd64 only)
#
# Checks:
#   - configure: the --with-*/--without-* flags of nginx -V are exactly build.sh's WITH_FLAGS (plus
#     --with-file-aio on amd64) and --without-* flags; the static and dynamic modules are exactly its
#     --add-module/--add-dynamic-module list; --user/--group www-data;
#   - hardening: -fstack-protector-strong and -D_FORTIFY_SOURCE=2 in --with-cc-opt, -pie, -z relro and -z now
#     in --with-ld-opt;
#   - OpenSSL: nginx built with OpenSSL 3 (and, if nginx reports another runtime version, that is 3 too);
#   - the image runs as www-data, UID 101;
#   - capabilities: cap_net_bind_service (effective, nothing else) on /nginx-ingress-controller,
#     /usr/local/nginx/sbin/nginx and /usr/bin/dumb-init, and no capability on any other file (read from
#     the exported filesystem: the image has no getcap);
#   - no setuid or setgid file, no world-writable file, no world-writable directory without the sticky bit.
# Needs docker and python3. Exit 0 ok, 1 a check failed, 2 usage.
{  # parsed as a whole before it runs: bash reads a script while executing it, and editing a running
   # script made it execute shifted code
set -euo pipefail
die() { echo "ERROR: $*" >&2; exit 1; }
[ $# = 3 ] || { sed -n '2,/^# Needs/p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
IMAGE="$1"; BUILD_SH="$2"; ARCH="$3"
[ -s "$BUILD_SH" ] || die "no $BUILD_SH"
case "$ARCH" in amd64|arm64) ;; *) die "ARCH must be amd64 or arm64" ;; esac
fail=0
bad() { echo "FAIL: $*" >&2; fail=1; }

# --- configure: intended (build.sh) against actual (nginx -V)
WITH_FLAGS=
eval "$(sed -n '/^WITH_FLAGS="/,/"$/p' "$BUILD_SH")"
[ -n "$WITH_FLAGS" ] || die "no WITH_FLAGS in $BUILD_SH"
[ "$ARCH" = arm64 ] || WITH_FLAGS+=" --with-file-aio"
want_flags="$( { printf '%s\n' $WITH_FLAGS; grep -oE -- '--without-[a-z0-9_-]+' "$BUILD_SH"; } | sort -u)"
want_mods="$(grep -oE -- '--add-(dynamic-)?module=\$BUILD_PATH/[^ "]+' "$BUILD_SH" | sed -E 's#=\$BUILD_PATH/#=#' | sort -u)"
nv="$(docker run --rm --entrypoint nginx "$IMAGE" -V 2>&1)" || die "nginx -V failed in $IMAGE"
args="$(sed -n 's/^configure arguments: //p' <<<"$nv")"
[ -n "$args" ] || die "nginx -V shows no configure arguments"
have_flags="$(tr ' ' '\n' <<<"$args" | grep -E -- '^--with(out)?-[a-z0-9_-]+$' | sort -u)"
have_mods="$(tr ' ' '\n' <<<"$args" | grep -oE -- '^--add-(dynamic-)?module=[^ ]+' | sed -E 's#=.*/#=#' | sort -u)"
if [ "$have_flags" != "$want_flags" ]; then
  bad "configure flags differ from build.sh (< build.sh, > nginx -V):"
  diff <(echo "$want_flags") <(echo "$have_flags") | grep -E '^[<>]' >&2 || true
fi
if [ "$have_mods" != "$want_mods" ]; then
  bad "modules differ from build.sh (< build.sh, > nginx -V):"
  diff <(echo "$want_mods") <(echo "$have_mods") | grep -E '^[<>]' >&2 || true
fi
grep -q -- '--user=www-data --group=www-data' <<<"$args" || bad "nginx is not configured --user=www-data --group=www-data"
cc_opt="$(grep -oE -- "--with-cc-opt='[^']*'" <<<"$args" || true)"; ld_opt="$(grep -oE -- "--with-ld-opt='[^']*'" <<<"$args" || true)"
for f in -fstack-protector-strong -D_FORTIFY_SOURCE=2; do grep -q -- "$f" <<<"$cc_opt" || bad "--with-cc-opt lacks $f"; done
for f in -pie -Wl,-z,relro -Wl,-z,now; do grep -q -- "$f" <<<"$ld_opt" || bad "--with-ld-opt lacks $f"; done
echo "configure: $(wc -l <<<"$have_flags") flags and $(wc -l <<<"$have_mods") modules as build.sh, user www-data, hardening flags"

# --- OpenSSL 3
built="$(sed -n 's/^built with OpenSSL \([0-9]*\)\..*/\1/p' <<<"$nv")"
[ "$built" = 3 ] || bad "nginx is built with OpenSSL ${built:-unknown}, expected 3"
running="$(sed -n 's/.*running with OpenSSL \([0-9]*\)\..*/\1/p' <<<"$nv")"
[ -z "$running" ] || [ "$running" = 3 ] || bad "nginx runs with OpenSSL $running, expected 3"
echo "OpenSSL: $(grep -o 'built with OpenSSL [^ ]*' <<<"$nv")${running:+, running with $running}"

# --- user
user="$(docker image inspect -f '{{.Config.User}}' "$IMAGE")"
[ "$user" = www-data ] || bad "the image runs as '$user', expected www-data"
uid="$(docker run --rm --entrypoint id "$IMAGE" -u www-data 2>/dev/null || true)"
[ "$uid" = 101 ] || bad "www-data is UID '${uid:-?}', expected 101"
echo "user: $user, UID $uid"

# --- the filesystem: capabilities, setuid/setgid, world-writable
cid="$(docker create "$IMAGE")"
fs="$(docker export "$cid" | python3 -I -c '
import struct, sys, tarfile
CAP_NET_BIND_SERVICE = 10
want = {"nginx-ingress-controller", "usr/local/nginx/sbin/nginx", "usr/bin/dumb-init"}
out, caps = [], {}
with tarfile.open(fileobj=sys.stdin.buffer, mode="r|") as t:
    for m in t:
        x = m.pax_headers.get("SCHILY.xattr.security.capability")
        if x is not None:
            # tarfile decodes PAX values as UTF-8 with surrogateescape; this gives back the raw bytes
            raw = x.encode("utf-8", "surrogateescape") if isinstance(x, str) else x
            magic, perm0, inh0 = struct.unpack("<III", raw[:12])
            perm1, inh1 = struct.unpack("<II", raw[12:20]) if len(raw) >= 20 else (0, 0)
            caps[m.name] = (magic, perm0 | perm1 << 32, inh0 | inh1 << 32)
        if m.isfile() and m.mode & 0o6000:
            out.append(f"setuid/setgid file: /{m.name} ({oct(m.mode)})")
        if m.isfile() and m.mode & 0o002:
            out.append(f"world-writable file: /{m.name} ({oct(m.mode)})")
        if m.isdir() and m.mode & 0o002 and not m.mode & 0o1000:
            out.append(f"world-writable directory without the sticky bit: /{m.name} ({oct(m.mode)})")
for name, (magic, perm, inh) in sorted(caps.items()):
    if name not in want:
        out.append(f"capability on /{name}: permitted {perm:#x}")
    elif perm != 1 << CAP_NET_BIND_SERVICE or inh != 0 or not magic & 1:
        out.append(f"/{name}: capabilities permitted {perm:#x}, inheritable {inh:#x}, effective {bool(magic & 1)}; expected cap_net_bind_service=ep only")
for name in sorted(want - set(caps)):
    out.append(f"/{name} has no capability, expected cap_net_bind_service=ep")
print("\n".join(out))
')" || { docker rm "$cid" >/dev/null; die "cannot read the filesystem of $IMAGE"; }
docker rm "$cid" >/dev/null
if [ -n "$fs" ]; then while IFS= read -r l; do bad "$l"; done <<<"$fs"; fi
[ -n "$fs" ] || echo "filesystem: cap_net_bind_service=ep on exactly the controller, nginx and dumb-init; no setuid/setgid or world-writable file"

[ "$fail" = 0 ] || die "the image is not as intended (above)"
echo "image manifest: as intended"
exit 0
}
