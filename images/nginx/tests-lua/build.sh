#!/bin/bash

# Copyright 2026 The Kubernetes Authors. All rights reserved.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# Builds the nginx the Lua module tests run against, from what rootfs/build.sh pins:
# the nginx tarball and patch series (without 00_drop-alias-root), LuaJIT, ngx_devel_kit,
# lua-nginx-module, stream-lua-nginx-module, lua-resty-core, lua-resty-lrucache and
# lua-resty-lock, each at build.sh's version and checked against its sha256 there.
# Differs from the image on purpose:
#   - AddressSanitizer for nginx and the modules (-DNGX_LUA_USE_ASSERT
#     -DNGX_LUA_ABORT_AT_PANIC as OpenResty's CI), NGX_DEBUG_PALLOC;
#   - LuaJIT with -DLUAJIT_USE_SYSMALLOC (its own allocator hides use-after-free of
#     Lua objects from ASan), -DLUA_USE_APICHECK and -DLUA_USE_ASSERT;
#   - only the core modules of build.sh's WITH_FLAGS besides the Lua ones.

set -o errexit
set -o nounset
set -o pipefail

ROOTFS=/src/rootfs
BUILD_SH="${ROOTFS}/build.sh"
PREFIX=/opt/nginx
LUAJIT=/opt/luajit
LUA_LIB=/opt/lua

# build.sh's pins: its export lines (plain values)
eval "$(grep -E '^export [A-Z0-9_]+=[^$`]*$' "${BUILD_SH}")"
WITH_FLAGS=
eval "$(sed -n '/^WITH_FLAGS="/,/"$/p' "${BUILD_SH}")"
WITHOUT_FLAGS=$(grep -oE -- '--without-[a-z0-9_-]+' "${BUILD_SH}" | tr '\n' ' ')
[[ "$(uname -m)" == "aarch64" ]] || WITH_FLAGS+=" --with-file-aio"
# PCRE1 with JIT, as the controller's nginx (build.sh links Alpine's libpcre, ModSecurity's library; no PCRE2
# in its builder). Said explicitly: test-nginx takes any nginx >= 1.25 without --without-pcre2 in `nginx -V`
# for PCRE2 and expects PCRE2's messages ("pcre2 JIT compiled successfully", pcre2_compile() errors).
[[ " ${WITHOUT_FLAGS} " == *" --without-pcre2 "* ]] || WITHOUT_FLAGS+=" --without-pcre2"

BUILD_DIR=$(mktemp -d)
cd "${BUILD_DIR}"

# fetch NAME: the get_src line of build.sh whose URL ends in /<$VAR>.tar.gz "NAME" (or nginx's), its sha256
# checked, extracted into ./NAME
fetch() {
  local name="$1" line hash url
  line="$(awk -v n="\"${name}\"" '/^get_src / { h = $2; getline; if ($NF == n || (n == "\"nginx\"" && $0 ~ /nginx\.org\/download/)) { print h, $1; exit } }' "${BUILD_SH}")"
  [[ -n "${line}" ]] || { echo "no get_src for ${name} in ${BUILD_SH}" >&2; exit 3; }
  hash="${line%% *}"; url="$(eval echo "${line#* }")"
  curl -fsSL -o "${name}.tar.gz" "${url}"
  echo "${hash}  ${name}.tar.gz" | sha256sum -c --quiet -
  mkdir -p "${name}"; tar -xzf "${name}.tar.gz" -C "${name}" --strip-components=1
  echo "${name}: ${url}"
}
for n in nginx luajit2 ngx_devel_kit lua-nginx-module stream-lua-nginx-module lua-resty-core lua-resty-lrucache lua-resty-lock; do
  fetch "${n}"
done

(cd luajit2 && make -j"$(nproc)" CCDEBUG=-g Q= PREFIX="${LUAJIT}" \
  XCFLAGS='-DLUAJIT_USE_SYSMALLOC -DLUA_USE_APICHECK -DLUA_USE_ASSERT' > /dev/null && make install PREFIX="${LUAJIT}" > /dev/null)

mkdir -p "${LUA_LIB}"
cp -r lua-resty-core/lib/* lua-resty-lrucache/lib/* lua-resty-lock/lib/* "${LUA_LIB}/"

cd nginx
applied=0
for p in "${ROOTFS}"/patches/*; do   # in name order, as build.sh's ls
  PATCH="${p##*/}"
  [[ "${PATCH}" != 00_drop-alias-root.patch ]] || continue
  if [[ "${PATCH}" == *.txt ]]; then patch -s -p0 < "${ROOTFS}/patches/${PATCH}"; else patch -s -p1 < "${ROOTFS}/patches/${PATCH}"; fi
  applied=$((applied + 1))
done

export LUAJIT_LIB="${LUAJIT}/lib" LUAJIT_INC="${LUAJIT}/include/luajit-2.1"
./configure \
  --prefix="${PREFIX}" \
  ${WITH_FLAGS} \
  ${WITHOUT_FLAGS} \
  --add-module="${BUILD_DIR}/ngx_devel_kit" \
  --add-module="${BUILD_DIR}/lua-nginx-module" \
  --add-module="${BUILD_DIR}/stream-lua-nginx-module" \
  --with-cc-opt="-g -O1 -fno-omit-frame-pointer -fsanitize=address -DNGX_DEBUG_PALLOC=1 -DNGX_LUA_USE_ASSERT -DNGX_LUA_ABORT_AT_PANIC -Wno-error" \
  --with-ld-opt="-fsanitize=address -Wl,-rpath,${LUAJIT}/lib" > /dev/null
make -j"$(nproc)" > /dev/null
make install > /dev/null

# each suite as its repository has it: the tests use paths relative to the repository root (t/cert/…, t::…)
mkdir -p /opt/lua-tests/http /opt/lua-tests/stream
cp -r "${BUILD_DIR}/lua-nginx-module/t" /opt/lua-tests/http/t
cp -r "${BUILD_DIR}/stream-lua-nginx-module/t" /opt/lua-tests/stream/t
# and OpenResty's CI layout beside them: t/123-lua-path.t sets LUA_PATH to ../lua-resty-core/lib/?.lua and
# ../lua-resty-lrucache/lib/?.lua only; without these nginx cannot load resty.core, and that bailout stopped
# the rest of the suite
mkdir -p /opt/lua-tests/lua-resty-core /opt/lua-tests/lua-resty-lrucache
ln -s "${LUA_LIB}" /opt/lua-tests/lua-resty-core/lib
ln -s "${LUA_LIB}" /opt/lua-tests/lua-resty-lrucache/lib

printf 'nginx=%s patches=%s (without 00) luajit=%s lua-nginx-module=%s stream-lua=%s resty-core=%s lrucache=%s lock=%s\n' \
  "${NGINX_VERSION}" "${applied}" "${LUAJIT_VERSION}" "${LUA_NGX_VERSION}" "${LUA_STREAM_NGX_VERSION}" \
  "${LUA_RESTY_CORE}" "${LUA_RESTY_CACHE}" "${LUA_RESTY_LOCK}" | tee "${PREFIX}/build-info"
"${PREFIX}/sbin/nginx" -V
cd /
rm -rf "${BUILD_DIR}"
