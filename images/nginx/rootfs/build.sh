#!/bin/bash
export PATH=/xbp/bin:$PATH  # xbp: git retries (/xbp/bin/git)
if [ -s /run/secrets/github_token ]; then export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=http.https://github.com/.extraheader GIT_CONFIG_VALUE_0="AUTHORIZATION: basic $(printf "x-access-token:%s" "$(cat /run/secrets/github_token)" | base64 | tr -d "\n")"; echo "GitHub fetches authenticated (build secret)"; fi  # xbp: optional GitHub token (BuildKit secret github_token)

# Copyright 2023 The Kubernetes Authors.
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

set -o errexit
set -o nounset
set -o pipefail

export NGINX_VERSION=1.31.11

# Check for recent changes: https://github.com/vision5/ngx_devel_kit/compare/v0.3.3...master
export NDK_VERSION=v0.3.6

# Check for recent changes: https://github.com/openresty/set-misc-nginx-module/compare/v0.33...master
export SETMISC_VERSION=v0.34

# Check for recent changes: https://github.com/openresty/headers-more-nginx-module/compare/v0.37...master
export MORE_HEADERS_VERSION=v0.42

# Check for recent changes: https://github.com/atomx/nginx-http-auth-digest/compare/v1.0.0...master
export NGINX_DIGEST_AUTH=v1.0.0

# Check for recent changes: https://github.com/owasp-modsecurity/ModSecurity-nginx/compare/v1.0.6...master
# v1.0.6 (2026-12-21; signed tag, commit a09a58221eff) fixes 2 advisories: a denied request no longer reaches a
# backend through error_page to a named location or post_action, nor a phase 4 deny's body after a failed If-Match.
# v1.0.5 (2026-12-14) fixed 12 (bypasses through error_page and internal redirects, a connection leak) and moved
# inspection to nginx's access phase. Behaviour changes: its CHANGES.
export MODSECURITY_VERSION=v1.0.6

# Check for recent changes: https://github.com/owasp-modsecurity/ModSecurity/compare/v3.0.19...v3/master
# v3.0.19 (2026-12-21) fixes 53 published advisories, 6 of them high (CPU and memory DoS through XML entity expansion,
# MULTIPART_PART_HEADERS copies and JSON/XML ancestor keys; FILES and ARGS bypasses through filename* and nested
# multipart/mixed uploads), most others bypasses in the multipart, XML and JSON parsers and the transformations;
# its stricter parsers and refused configuration forms are behaviour changes (its release notes, our upgrade note).
# v3.0.18 fixed 18, v3.0.17 8, v3.0.16 CVE-2026-52747, v3.0.15 several buffer overflows.
# The tag (signed) must resolve to this commit.
export MODSECURITY_LIB_VERSION=v3.0.19
export MODSECURITY_LIB_COMMIT=3e7c72a5da28805b9b39b1f08da86eebe4b48aa1
# libinjection in libmodsecurity: v4.0.3 instead of the v4.0.0 that v3.0.17 bundles (others/libinjection), for
# GHSA-r97g-xfh2-h3jj (@detectXSS missed TAB, CR, &Tab; and &NewLine; in javascript: URLs; CRS 941100) and the
# detection fixes of v4.0.1/v4.0.2. v3.0.18 and v3.0.19 bundle this very commit (ModSecurity PR #3789): the pin stays as the
# check that it does (and check-updates.sh watches libinjection by it). v4.0.3 is a lightweight tag: the commit decides.
export MODSECURITY_LIBINJECTION_TAG=v4.0.3
export MODSECURITY_LIBINJECTION_COMMIT=40946c5c6a0800a6d6c77d829635e66a6353a934

# Check for recent changes: https://github.com/coreruleset/coreruleset/compare/v4.32.0...main
# v4.32.0 (2026-12-22, signed tag) fixes 10 advisories (1 critical: a collection variable chain bypass; ReDoS in
# 941160, 941310, 942190, 942330/942360-942362, 933210, 934200 and the RCE prefixes; an upload extension bypass);
# rule 942190's exec ... xp_cmdshell and select ... user( checks moved to the new rule 942570.
export OWASP_MODSECURITY_CRS_VERSION=v4.32.0
# git clone -b has no checksum: the tag must resolve to this commit
export OWASP_MODSECURITY_CRS_COMMIT=8721d76b6a308862871bf9ce7f00f4886a49da10

# Check for recent changes: https://github.com/openresty/lua-nginx-module/compare/v0.10.28...master
# v0.10.32rc9 (2026-12-28), by its commit: since our previous pin (a reviewed master commit after v0.10.32rc8)
# the Lua balancer keeps its own keepalive settings (with nginx patch 42, OpenResty's companion core patch),
# abandoned Lua contexts are cleaned up across redirects and errors, stricter guards, and the ngx.resolve API
# that lua-resty-core v0.1.35rc4 wraps (unused here). <VAR>_TAG names the newest tag a commit pin contains:
# check-updates.sh reports a newer tag against it, which then replaces the commit.
export LUA_NGX_VERSION=95ef1f5ebeaed5d9191efd56532b26169cdfb49f
export LUA_NGX_VERSION_TAG=v0.10.32rc9

# Check for recent changes: https://github.com/openresty/stream-lua-nginx-module/compare/v0.0.16...master
# v0.0.20rc5 (2026-12-20), by its commit: the 28 bugfixes after v0.0.20rc4 we had (with the core-resolver feature,
# 925b2fb, unused), and since then shdict:ttl() right after a key expired, stricter guards, and the downstream SSL
# context shared by all SSL phases.
export LUA_STREAM_NGX_VERSION=4012e81252a1770934add3483967d4936e9ea30a
export LUA_STREAM_NGX_VERSION_TAG=v0.0.20rc5

# Check for recent changes: https://github.com/openresty/lua-upstream-nginx-module/compare/v0.07...master
export LUA_UPSTREAM_VERSION=v0.08

# Check for recent changes: https://github.com/openresty/lua-cjson/compare/2.1.0.14...master
export LUA_CJSON_VERSION=2.1.0.20

# Check for recent changes: https://github.com/leev/ngx_http_geoip2_module/compare/445df24ef3781e488cee3dfe8a1e111997fc1dfe...master
export GEOIP2_VERSION=445df24ef3781e488cee3dfe8a1e111997fc1dfe

# Check for recent changes: https://github.com/openresty/luajit2/compare/v2.1-20250117...v2.1-agentzh
# v2.1-agentzh after v2.1-20261117 (2026-11-29): LuaJIT's fixes merged since, among them b82d612 (buf->L reset
# after a __tostring metamethod) and 5087291 (FFI unsinking of VLA/VLS allocations).
export LUAJIT_VERSION=9138a5dfce027b7596e82931b37c0176ec3813c4
export LUAJIT_VERSION_TAG=v2.1-20261117

# Check for recent changes: https://github.com/openresty/lua-resty-balancer/compare/v0.05...master
export LUA_RESTY_BALANCER=v0.05

# Check for recent changes: https://github.com/openresty/lua-resty-lrucache/compare/v0.15...master
export LUA_RESTY_CACHE=v0.15

# Check for recent changes: https://github.com/openresty/lua-resty-core/compare/v0.1.31...master
# v0.1.35rc4: the Lua side of lua-nginx-module v0.10.32rc9 (its ngx.resolve API)
export LUA_RESTY_CORE=v0.1.35rc4

# Check for recent changes: https://github.com/cloudflare/lua-resty-cookie/compare/f418d77082eaef48331302e84330488fdc810ef4...master
export LUA_RESTY_COOKIE_VERSION=f418d77082eaef48331302e84330488fdc810ef4

# Check for recent changes: https://github.com/openresty/lua-resty-dns/compare/v0.23...master
export LUA_RESTY_DNS=v0.24

# Check for recent changes: https://github.com/ledgetech/lua-resty-http/compare/v0.17.2...master
export LUA_RESTY_HTTP=v0.17.2

# Check for recent changes: https://github.com/openresty/lua-resty-lock/compare/v0.09...master
export LUA_RESTY_LOCK=v0.10

# Check for recent changes: https://github.com/openresty/lua-resty-upload/compare/v0.11...master
export LUA_RESTY_UPLOAD_VERSION=v0.11

# Check for recent changes: https://github.com/openresty/lua-resty-string/compare/v0.16...master
export LUA_RESTY_STRING_VERSION=v0.19

# Check for recent changes: https://github.com/openresty/lua-resty-memcached/compare/v0.17...master
export LUA_RESTY_MEMCACHED_VERSION=v0.18

# Check for recent changes: https://github.com/openresty/lua-resty-redis/compare/v0.31...master
export LUA_RESTY_REDIS_VERSION=v0.34

# Check for recent changes: https://github.com/api7/lua-resty-ipmatcher/compare/3e93c53eb8c9884efe939ef070486a0e507cc5be...master
export LUA_RESTY_IPMATCHER_VERSION=3e93c53eb8c9884efe939ef070486a0e507cc5be

# Check for recent changes: https://github.com/microsoft/mimalloc/compare/v2.2.4...main
export MIMALOC_VERSION=v2.2.4

# Check for recent changes: https://github.com/open-telemetry/opentelemetry-cpp/compare/v1.19.0...main
export OPENTELEMETRY_CPP_VERSION=v1.19.0

# Check for recent changes: https://github.com/open-telemetry/opentelemetry-proto/compare/v1.5.0...main
export OPENTELEMETRY_PROTO_VERSION=v1.5.0


# Check for recent changes: https://github.com/ssdeep-project/ssdeep/compare/5ae3e5363281eacfac6292aebe77ebb0bde18c6e...master
export SSDEEP_VERSION=5ae3e5363281eacfac6292aebe77ebb0bde18c6e

export BUILD_PATH=/tmp/build

ARCH=$(uname -m)

get_src()
{
  hash="$1"
  url="$2"
  dest="${3-}"
  ARGS=""
  f=$(basename "$url")

  echo "Downloading $url"

  # -f: an error page is a failed download, not a file whose sha256 is wrong; retries: one network error or
  # 5xx among these ~30 downloads must not cost the whole build; --retry-max-time: a server's Retry-After may ask for an hour, and -s hides the wait
  curl -fsSL --retry 5 --retry-all-errors --retry-max-time 300 "$url" -o "$f"
  # abort the build when the download does not match the recorded sha256
  echo "$hash  $f" | sha256sum -c - || exit 10
  if [ ! -z "$dest" ]; then
        mkdir ${BUILD_PATH}/${dest}
        ARGS="-C ${BUILD_PATH}/${dest} --strip-components=1"
  fi
  tar xvzf "$f" $ARGS
  rm -rf "$f"
}

# install required packages to build
# Dependencies from "ninja" and below are OTEL dependencies
apk add \
  bash \
  gcc \
  clang \
  libc-dev \
  make \
  automake \
  openssl-dev \
  pcre-dev \
  zlib-dev \
  linux-headers \
  libxslt-dev \
  gd-dev \
  perl-dev \
  libedit-dev \
  mercurial \
  alpine-sdk \
  findutils \
  curl \
  ca-certificates \
  patch \
  libaio-dev \
  openssl \
  cmake \
  util-linux \
  lmdb-tools \
  wget \
  curl-dev \
  libprotobuf \
  git g++ pkgconf flex bison doxygen yajl-dev lmdb-dev libtool autoconf libxml2 libxml2-dev \
  python3 \
  libmaxminddb-dev \
  bc \
  unzip \
  dos2unix \
  yaml-cpp \
  coreutils \
  ninja \
  gtest-dev \
  git \
  build-base \
  pkgconfig \
  c-ares-dev \
  re2-dev \
  grpc-dev \
  protobuf-dev

# apk add -X http://dl-cdn.alpinelinux.org/alpine/edge/testing opentelemetry-cpp-dev

mkdir -p /etc/nginx

mkdir --verbose -p "$BUILD_PATH"
cd "$BUILD_PATH"

# download, verify and extract the source files
get_src 70a9423c0adb82c6092ce2aed7b724c0fb5a50ca15749b1be36f5d76eb19915e \
        "https://nginx.org/download/nginx-$NGINX_VERSION.tar.gz"

get_src e3438a71130b63760ac4accec9f77ac8f91ad8f778e1940b061e9ea83dd62fe7 \
        "https://github.com/openresty/ngx_devel_kit/archive/$NDK_VERSION.tar.gz" "ngx_devel_kit"

get_src e0330194b72f2fe4c0ce3ece06b02dc4aa0ab491eb75bf42c6f5e283912e468c \
        "https://github.com/open-telemetry/opentelemetry-cpp/archive/$OPENTELEMETRY_CPP_VERSION.tar.gz" "opentelemetry-cpp"

get_src 08f40636adbc5f33d2084bd8e7b64e491dd0239d1a95021dbffbdf1ca8cea454 \
        "https://github.com/open-telemetry/opentelemetry-proto/archive/$OPENTELEMETRY_PROTO_VERSION.tar.gz" "opentelemetry-proto"

get_src f083e6a68520a9dfa09f0afbeb88ab7539f479cc5af91d8607ae2ab1874f9898 \
        "https://github.com/openresty/set-misc-nginx-module/archive/$SETMISC_VERSION.tar.gz" "set-misc-nginx-module"

get_src 6f0e023e40149b19c8f9548a648ac53ac010e27829aee109abe88106609c041f \
        "https://github.com/openresty/headers-more-nginx-module/archive/$MORE_HEADERS_VERSION.tar.gz" "headers-more-nginx-module"

get_src f09851e6309560a8ff3e901548405066c83f1f6ff88aa7171e0763bd9514762b \
        "https://github.com/atomx/nginx-http-auth-digest/archive/$NGINX_DIGEST_AUTH.tar.gz" "nginx-http-auth-digest"

get_src d9c8a6fd8b3d23a82255c53d06f2c5fac283f89058adb6ca6ffa5af9ed0c2d31 \
        "https://github.com/owasp-modsecurity/ModSecurity-nginx/archive/$MODSECURITY_VERSION.tar.gz" "ModSecurity-nginx"

get_src 53418d03fbb9e98629541980f699ec79395ed2723895bfb61a3099c994741550 \
        "https://github.com/openresty/lua-nginx-module/archive/$LUA_NGX_VERSION.tar.gz" "lua-nginx-module"

get_src ecb51ef1bfa4dd2c3aa5cc81f23814f28a53a7362b8e2abf931d60b6215e0dde \
        "https://github.com/openresty/stream-lua-nginx-module/archive/$LUA_STREAM_NGX_VERSION.tar.gz" "stream-lua-nginx-module"

get_src 722620a74a8f75ac154691933d2ae4969b2173061476a3d3bf0de2b9891a0e45 \
        "https://github.com/openresty/lua-upstream-nginx-module/archive/$LUA_UPSTREAM_VERSION.tar.gz" "lua-upstream-nginx-module"

get_src 7b04fd9ccddcc4f3e14e34903e3ba9dbb71148f440edf45d29227cb173abf9c8 \
        "https://github.com/openresty/luajit2/archive/$LUAJIT_VERSION.tar.gz" "luajit2"

get_src 5e2113ed09cdd710908df8c6d1630616eeacb9216ef8705a06c25733394ddf28 \
        "https://github.com/leev/ngx_http_geoip2_module/archive/$GEOIP2_VERSION.tar.gz" "ngx_http_geoip2_module"

get_src deb4ab1ffb9f3d962c4b4a2c4bdff692b86a209e3835ae71ebdf3b97189e40a9 \
        "https://github.com/openresty/lua-resty-upload/archive/$LUA_RESTY_UPLOAD_VERSION.tar.gz" "lua-resty-upload"

get_src 8b3e17e8796f083228b89ddd013bcc688c7d15afcc721c70059fd4a8bf2355dc \
        "https://github.com/openresty/lua-resty-string/archive/$LUA_RESTY_STRING_VERSION.tar.gz" "lua-resty-string"

get_src 8b2ff4edefc240dea0d3adb9dd065a42e8c09e06ba8bb0a188464cf76c9e4d06 \
        "https://github.com/openresty/lua-resty-balancer/archive/$LUA_RESTY_BALANCER.tar.gz" "lua-resty-balancer"

get_src 13b1245c93c5dda0868adc79e2539e08f7deb318c7d8aefe00b4aefd93e50592 \
        "https://github.com/openresty/lua-resty-core/archive/$LUA_RESTY_CORE.tar.gz" "lua-resty-core"

get_src a99fb872aa731274ac70453cd4e6b2e0e8fb978893063d512ca67c7c332510e1 \
        "https://github.com/openresty/lua-cjson/archive/$LUA_CJSON_VERSION.tar.gz" "lua-cjson"

get_src c0217456f4c36bb9ebbf7dbcd733e3d70734330364c88df73e703c4777521ff9 \
        "https://github.com/cloudflare/lua-resty-cookie/archive/$LUA_RESTY_COOKIE_VERSION.tar.gz" "lua-resty-cookie"

get_src 8cf1a22e0d5b8f35cb0b2e14c58fcb3aa505a8fb6e956817f0cdb1f06593f072 \
        "https://github.com/openresty/lua-resty-lrucache/archive/$LUA_RESTY_CACHE.tar.gz" "lua-resty-lrucache"

get_src f64586a423e3a820279210e0425fc4624a0e404065eeed33f981f824cab586bc \
        "https://github.com/openresty/lua-resty-lock/archive/$LUA_RESTY_LOCK.tar.gz" "lua-resty-lock"

get_src 06e08aec4290ee83b505a0b9fa66fa4e9fbe729ce505bc88f3dc2093789223f7 \
        "https://github.com/openresty/lua-resty-dns/archive/$LUA_RESTY_DNS.tar.gz" "lua-resty-dns"

get_src 3da18ca8582243eff28302591e36651dc7fab046e77336aa4a6fa718bccce4a2 \
        "https://github.com/ledgetech/lua-resty-http/archive/$LUA_RESTY_HTTP.tar.gz" "lua-resty-http"

get_src 3567144cfa26e63453960ec347137f47403b264af071385d2f16b8434eb3736e \
        "https://github.com/openresty/lua-resty-memcached/archive/$LUA_RESTY_MEMCACHED_VERSION.tar.gz" "lua-resty-memcached"

get_src 427fde15a4ad2237c947368bee2c443bf8f402e339f64bf3716de324c6afb613 \
        "https://github.com/openresty/lua-resty-redis/archive/$LUA_RESTY_REDIS_VERSION.tar.gz" "lua-resty-redis"

get_src bf4f89c0c00d1e986260d22180cbccbd2016eb054b5c2adcc1b6ee0ff773032f \
        "https://github.com/api7/lua-resty-ipmatcher/archive/$LUA_RESTY_IPMATCHER_VERSION.tar.gz" "lua-resty-ipmatcher"

get_src 754a98de5e2912fddbeaf24830f982b4540992f1bab4a0a8796ee118e0752bda \
        "https://github.com/microsoft/mimalloc/archive/${MIMALOC_VERSION}.tar.gz" "mimalloc"


get_src f12ee3b74f76f77380863fd4f7b0eca9f72e8a5a51389b5e3315b51140a470f8 \
        "https://github.com/ssdeep-project/ssdeep/archive/$SSDEEP_VERSION.tar.gz" "ssdeep"

# improve compilation times
CORES=$(($(grep -c ^processor /proc/cpuinfo) - 1))

export MAKEFLAGS=-j${CORES}
export CTEST_BUILD_FLAGS=${MAKEFLAGS}

# Install luajit from openresty fork
export LUAJIT_LIB=/usr/local/lib
export LUA_LIB_DIR="$LUAJIT_LIB/lua"
export LUAJIT_INC=/usr/local/include/luajit-2.1

cd "$BUILD_PATH/luajit2"
make CCDEBUG=-g
make install

ln -s /usr/local/bin/luajit /usr/local/bin/lua
ln -s "$LUAJIT_INC" /usr/local/include/lua

cd "$BUILD_PATH/opentelemetry-cpp"
export CXXFLAGS="-DBENCHMARK_HAS_NO_INLINE_ASSEMBLY"
cmake -B build -G Ninja -Wno-dev \
        -DOTELCPP_PROTO_PATH="${BUILD_PATH}/opentelemetry-proto/" \
        -DCMAKE_INSTALL_PREFIX=/usr \
        -DBUILD_SHARED_LIBS=ON \
        -DBUILD_TESTING="OFF" \
        -DBUILD_W3CTRACECONTEXT_TEST="OFF" \
        -DCMAKE_BUILD_TYPE=None \
        -DWITH_ABSEIL=ON \
        -DWITH_STL=ON \
        -DWITH_EXAMPLES=OFF \
        -DWITH_ZPAGES=OFF \
        -DWITH_OTLP_GRPC=ON \
        -DWITH_OTLP_HTTP=ON \
        -DWITH_ZIPKIN=ON \
        -DWITH_PROMETHEUS=OFF \
        -DWITH_ASYNC_EXPORT_PREVIEW=OFF \
        -DWITH_METRICS_EXEMPLAR_PREVIEW=OFF
      cmake --build build
      cmake --install build

# Git tuning
git config --global --add core.compression -1

# Get Brotli source and deps. The submodule gives the headers only: the modules link libbrotlienc and
# libbrotlicommon dynamically (ngx_brotli's filter/config), and that is Alpine's brotli-libs, here by way of
# curl-dev, in the image by way of libcurl. An OS refresh therefore updates the encoder.
cd "$BUILD_PATH"
git clone --depth=100 https://github.com/google/ngx_brotli.git
cd ngx_brotli
git reset --hard 53e0fb55f250f48fe80c0ddbf6c0f7103cdbaae1
git submodule init
git submodule update

cd "$BUILD_PATH/ssdeep"

./bootstrap
./configure

make
make install

# build modsecurity library
cd "$BUILD_PATH"
git clone -n https://github.com/owasp-modsecurity/ModSecurity
cd ModSecurity/
git checkout $MODSECURITY_LIB_VERSION
[ "$(git rev-parse HEAD)" = "$MODSECURITY_LIB_COMMIT" ] || { echo "ModSecurity $MODSECURITY_LIB_VERSION is $(git rev-parse HEAD), expected $MODSECURITY_LIB_COMMIT" >&2; exit 11; }
# Recursive: since v3.0.15 ModSecurity bundles Mbed TLS 4.x, which has its own submodules
# (framework, tf-psa-crypto); without them configure fails with "Mbed TLS was not found".
git submodule update --init --recursive
# libinjection at the pinned commit (see MODSECURITY_LIBINJECTION_COMMIT). v3.0.17's others/Makefile.am also
# overrides libinjection's own version string with `git describe`, which names a lightweight tag's commit
# v4.0.0-21-g40946c5; as on v3/master, that line goes and libinjection reports its own version.
git -C others/libinjection checkout -q "$MODSECURITY_LIBINJECTION_COMMIT" 2>/dev/null ||
  { git -C others/libinjection fetch -q origin "$MODSECURITY_LIBINJECTION_COMMIT" &&
    git -C others/libinjection checkout -q "$MODSECURITY_LIBINJECTION_COMMIT"; }
[ "$(git -C others/libinjection rev-parse HEAD)" = "$MODSECURITY_LIBINJECTION_COMMIT" ] ||
  { echo "others/libinjection is not $MODSECURITY_LIBINJECTION_COMMIT" >&2; exit 12; }
# v3.0.18 dropped that line itself; remove it only where it is still there
if grep -q '^libinjection_la_CFLAGS = -D LIBINJECTION_VERSION=' others/Makefile.am; then
  sed -i '/^libinjection_la_CFLAGS = -D LIBINJECTION_VERSION=/d' others/Makefile.am
fi
grep -q "\"${MODSECURITY_LIBINJECTION_TAG#v}\"" others/libinjection/src/libinjection_sqli.c ||
  { echo "libinjection at $MODSECURITY_LIBINJECTION_COMMIT does not say ${MODSECURITY_LIBINJECTION_TAG#v}" >&2; exit 12; }

sh build.sh

# The LuaJIT 2.1 workaround for issue #1909 (sed into build/lua.m4 by line number) is gone:
# v3.0.16 rewrote lua.m4 (98 lines) and sets -DWITH_LUA_JIT_2_1 itself; the old line numbers
# would silently match nothing. configure finds the LuaJIT built above (/usr/local/include/luajit-2.1)
# and builds ModSecurity with Lua (-DWITH_LUA -DWITH_LUA_JIT_2_1, CI build log 2026-12-09), which
# upstream's workaround existed for: SecRuleScript and @inspectFile with Lua scripts.

#
# As of Alpine v3.23.0, building ModSecurity fails with:
#
# headers/modsecurity/collection/collection.h:x:x: error: 'int32_t' has not been declared
# headers/modsecurity/collection/collection.h:x:x: note: 'int32_t' is defined in header '<cstdint>'; this is probably fixable by adding '#include <cstdint>'
#
# Sadly this has not been fixed upstream, yet, so we manually patch it here.
#
grep -q '#include <cstdint>' headers/modsecurity/collection/collection.h ||
  sed -i '24i #include <cstdint>' headers/modsecurity/collection/collection.h  # included upstream since v3.0.15

# v3.0.16 made PCRE2 the default (3.0.14 defaulted to legacy PCRE); keep legacy PCRE so
# ModSecurity uses the same regex library as nginx (libpcre.so.1) and CRS matching is unchanged.
# Alpine's libpcre has JIT: configure reports "checking for PCRE JIT... yes" and builds with
# -DPCRE_HAVE_JIT, so rules are studied with PCRE_STUDY_JIT_COMPILE (CI build log 2026-12-09). A
# quadratic CRS regex still backtracks under JIT, only faster; SecPcreMatchLimit bounds it either way.
./configure \
  --with-pcre \
  --disable-doxygen-doc \
  --disable-doxygen-html \
  --disable-examples

make
make install

mkdir -p /etc/nginx/modsecurity
cp modsecurity.conf-recommended /etc/nginx/modsecurity/modsecurity.conf
cp unicode.mapping /etc/nginx/modsecurity/unicode.mapping

# Replace serial logging with concurrent
sed -i 's|SecAuditLogType Serial|SecAuditLogType Concurrent|g' /etc/nginx/modsecurity/modsecurity.conf

# Concurrent logging implies the log is stored in several files
echo "SecAuditLogStorageDir /var/log/audit/" >> /etc/nginx/modsecurity/modsecurity.conf

# this repository's rules for every ModSecurity deployment, with or without CRS (xbp/modsecurity-conf/*.conf), after
# the recommended file's; none at the moment: our 200009 (a raw "#" in the request target) is the recommended file's
# own since libmodsecurity v3.0.19, and a second rule with its id makes nginx -t fail ("Rule id: 200009 is duplicated")
for f in /xbp/modsecurity-conf/*.conf; do
  [ -e "$f" ] || continue
  cat "$f" >> /etc/nginx/modsecurity/modsecurity.conf
done

# Download owasp modsecurity crs
cd /etc/nginx/

git clone -b $OWASP_MODSECURITY_CRS_VERSION https://github.com/coreruleset/coreruleset
[ "$(git -C coreruleset rev-parse HEAD)" = "$OWASP_MODSECURITY_CRS_COMMIT" ] || {
  echo "coreruleset $OWASP_MODSECURITY_CRS_VERSION is not commit $OWASP_MODSECURITY_CRS_COMMIT"; exit 1; }
mv coreruleset owasp-modsecurity-crs
cd owasp-modsecurity-crs

mv crs-setup.conf.example crs-setup.conf
mv rules/REQUEST-900-EXCLUSION-RULES-BEFORE-CRS.conf.example rules/REQUEST-900-EXCLUSION-RULES-BEFORE-CRS.conf
mv rules/RESPONSE-999-EXCLUSION-RULES-AFTER-CRS.conf.example rules/RESPONSE-999-EXCLUSION-RULES-AFTER-CRS.conf
# this repository's rules next to CRS's (xbp/modsecurity/: REQUEST-922-...-XBP-*, after CRS's 922 file, before
# the blocking evaluation in 949), e.g. the RFC 2231 filename* rule for ModSecurity GHSA-5pww-8rfg-9crf
cp /xbp/modsecurity/*.conf rules/
cd ..

# OWASP CRS v4 rules
# All rule files in CRS order (alphabetical, as CRS documents it): a fixed list silently missed
# RESPONSE-956-DATA-LEAKAGES-RUBY.conf and, since CRS 4.2x, REQUEST-999-COMMON-EXCEPTIONS-AFTER.conf.
echo "
Include /etc/nginx/owasp-modsecurity-crs/crs-setup.conf
Include /etc/nginx/owasp-modsecurity-crs/rules/*.conf
" > /etc/nginx/owasp-modsecurity-crs/nginx-modsecurity.conf

# build nginx
cd "$BUILD_PATH/nginx-$NGINX_VERSION"

# apply nginx patches
for PATCH in `ls /patches`;do
  echo "Patch: $PATCH"
  if [[ "$PATCH" == *.txt ]]; then
    patch -p0 < /patches/$PATCH
  else
    patch -p1 < /patches/$PATCH
  fi
done

# --with-debug as upstream builds: debug logging is compiled in but runs only at error_log level debug,
# which the controller never sets unless the ConfigMap asks for it (error-log-level); kept (decided
# 2026-12-09), so a debug log stays possible when troubleshooting.
WITH_FLAGS="--with-debug \
  --with-compat \
  --with-pcre-jit \
  --with-http_ssl_module \
  --with-http_stub_status_module \
  --with-http_realip_module \
  --with-http_auth_request_module \
  --with-http_addition_module \
  --with-http_gzip_static_module \
  --with-http_sub_module \
  --with-http_v2_module \
  --with-http_v3_module \
  --with-stream \
  --with-stream_ssl_module \
  --with-stream_realip_module \
  --with-stream_ssl_preread_module \
  --with-threads \
  --with-http_secure_link_module \
  --with-http_gunzip_module"

# "Combining -flto with -g is currently experimental and expected to produce unexpected results."
# https://gcc.gnu.org/onlinedocs/gcc/Optimize-Options.html
CC_OPT="-g -O2 -fPIE -fstack-protector-strong \
  -Wformat \
  -Werror=format-security \
  -Wno-deprecated-declarations \
  -fno-strict-aliasing \
  -D_FORTIFY_SOURCE=2 \
  --param=ssp-buffer-size=4 \
  -DTCP_FASTOPEN=23 \
  -fPIC \
  -Wno-cast-function-type"

LD_OPT="-fPIE -fPIC -pie -Wl,-z,relro -Wl,-z,now"

if [[ ${ARCH} != "aarch64" ]]; then
  WITH_FLAGS+=" --with-file-aio"
fi

if [[ ${ARCH} == "x86_64" ]]; then
  CC_OPT+=' -m64 -mtune=generic'
fi

WITH_MODULES=" \
  --add-module=$BUILD_PATH/ngx_devel_kit \
  --add-module=$BUILD_PATH/set-misc-nginx-module \
  --add-module=$BUILD_PATH/headers-more-nginx-module \
  --add-module=$BUILD_PATH/lua-nginx-module \
  --add-module=$BUILD_PATH/stream-lua-nginx-module \
  --add-module=$BUILD_PATH/lua-upstream-nginx-module \
  --add-dynamic-module=$BUILD_PATH/nginx-http-auth-digest \
  --add-dynamic-module=$BUILD_PATH/ModSecurity-nginx \
  --add-dynamic-module=$BUILD_PATH/ngx_http_geoip2_module \
  --add-dynamic-module=$BUILD_PATH/ngx_brotli"

./configure \
  --prefix=/usr/local/nginx \
  --conf-path=/etc/nginx/nginx.conf \
  --modules-path=/etc/nginx/modules \
  --http-log-path=/var/log/nginx/access.log \
  --error-log-path=/var/log/nginx/error.log \
  --lock-path=/var/lock/nginx.lock \
  --pid-path=/run/nginx.pid \
  --http-client-body-temp-path=/var/lib/nginx/body \
  --http-fastcgi-temp-path=/var/lib/nginx/fastcgi \
  --http-proxy-temp-path=/var/lib/nginx/proxy \
  --http-scgi-temp-path=/var/lib/nginx/scgi \
  --http-uwsgi-temp-path=/var/lib/nginx/uwsgi \
  ${WITH_FLAGS} \
  --without-mail_pop3_module \
  --without-mail_smtp_module \
  --without-mail_imap_module \
  --without-http_uwsgi_module \
  --without-http_scgi_module \
  --with-cc-opt="${CC_OPT}" \
  --with-ld-opt="${LD_OPT}" \
  --user=www-data \
  --group=www-data \
  ${WITH_MODULES}

make
make modules
make install

# Check for recent changes: https://github.com/open-telemetry/opentelemetry-cpp-contrib/compare/8933841f0a7f8737f61404cf0a64acf6b079c8a5...main
export OPENTELEMETRY_CONTRIB_COMMIT=8933841f0a7f8737f61404cf0a64acf6b079c8a5
cd "$BUILD_PATH"

git clone https://github.com/open-telemetry/opentelemetry-cpp-contrib.git opentelemetry-cpp-contrib-${OPENTELEMETRY_CONTRIB_COMMIT}

cd ${BUILD_PATH}/opentelemetry-cpp-contrib-${OPENTELEMETRY_CONTRIB_COMMIT}
git reset --hard ${OPENTELEMETRY_CONTRIB_COMMIT}

export OTEL_TEMP_INSTALL=/tmp/otel
mkdir -p ${OTEL_TEMP_INSTALL}

cd ${BUILD_PATH}/opentelemetry-cpp-contrib-${OPENTELEMETRY_CONTRIB_COMMIT}/instrumentation/nginx
# xbp: the module is compiled against this image's nginx, the patched and configured tree built above (its
# objs/ngx_auto_config.h and the include paths of its objs/Makefile), not against what the module's nginx.cmake
# fetches: http://nginx.org/download/nginx-<version>.tar.gz, over http and unverified, configured alone. Patches
# that change nginx's structures would otherwise not be in the module's view of them (Chainguard's fork #76: no
# spans on its 1.27.1). Both are configured --with-compat, so the module stays loadable.
NGINX_TREE="$BUILD_PATH/nginx-$NGINX_VERSION"
otel_incs="$(awk '/^ALL_INCS = /{f = 1} f {more = /\\$/; sub(/\\$/, ""); line = line " " $0; if (!more) exit}
  END{n = split(line, a, /[ \t]+/); for (i = 1; i <= n; i++) if (a[i] == "-I") print a[i+1]; else if (a[i] ~ /^-I./) print substr(a[i], 3)}' \
  "$NGINX_TREE/objs/Makefile" | while read -r d; do case "$d" in /*) echo "$d" ;; *) echo "$NGINX_TREE/$d" ;; esac; done)"
if [ -z "$otel_incs" ] || ! grep -qx "$NGINX_TREE/objs" <<<"$otel_incs"; then
  echo "no include paths with objs/ in $NGINX_TREE/objs/Makefile" >&2; exit 1
fi
{ echo 'add_custom_target(project_nginx)'; echo 'set(NGINX_INCLUDE_DIRS'; awk '{print "  " $0}' <<<"$otel_incs"; echo ')'; } > nginx.cmake
cat nginx.cmake
mkdir -p build
cd build
cmake -DCMAKE_BUILD_TYPE=Release \
        -G Ninja \
        -DCMAKE_CXX_STANDARD=17 \
        -DCMAKE_INSTALL_PREFIX=${OTEL_TEMP_INSTALL} \
        -DBUILD_SHARED_LIBS=ON \
        -DNGINX_VERSION=${NGINX_VERSION} \
        ..
cmake --build . -j ${CORES} --target install

mkdir -p /etc/nginx/modules
cp ${OTEL_TEMP_INSTALL}/otel_ngx_module.so /etc/nginx/modules/otel_ngx_module.so


cd "$BUILD_PATH/lua-resty-core"
make install

cd "$BUILD_PATH/lua-resty-balancer"
make all
make install

export LUA_INCLUDE_DIR=/usr/local/include/luajit-2.1
ln -s $LUA_INCLUDE_DIR /usr/include/lua5.1

cd "$BUILD_PATH/lua-cjson"
make all
make install

cd "$BUILD_PATH/lua-resty-cookie"
make all
make install

cd "$BUILD_PATH/lua-resty-lrucache"
make install

cd "$BUILD_PATH/lua-resty-dns"
make install

cd "$BUILD_PATH/lua-resty-lock"
make install

# required for OCSP verification
cd "$BUILD_PATH/lua-resty-http"
make install

cd "$BUILD_PATH/lua-resty-upload"
make install

cd "$BUILD_PATH/lua-resty-string"
make install

cd "$BUILD_PATH/lua-resty-memcached"
make install

cd "$BUILD_PATH/lua-resty-redis"
make install

cd "$BUILD_PATH/lua-resty-ipmatcher"
INST_LUADIR=/usr/local/lib/lua make install

cd "$BUILD_PATH/mimalloc"
mkdir -p out/release
cd out/release

# See this issue for why we disable architecture specific optimizations: https://github.com/kubernetes/ingress-nginx/issues/13608.
cmake -DMI_NO_OPT_ARCH=ON ../..

make
make install

# update image permissions
writeDirs=( \
  /etc/nginx \
  /usr/local/nginx \
  /opt/modsecurity/var/log \
  /opt/modsecurity/var/upload \
  /opt/modsecurity/var/audit \
  /var/log/audit \
  /var/log/nginx \
);

adduser -S -D -H -u 101 -h /usr/local/nginx -s /sbin/nologin -G www-data -g www-data www-data

for dir in "${writeDirs[@]}"; do
  mkdir -p ${dir};
  chown -R www-data:www-data ${dir};
done

rm -rf /etc/nginx/owasp-modsecurity-crs/.git
rm -rf /etc/nginx/owasp-modsecurity-crs/tests

# remove .a files
find /usr/local -name "*.a" -print | xargs /bin/rm
