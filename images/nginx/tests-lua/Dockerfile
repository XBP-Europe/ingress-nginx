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

# Lua module tests for the patched nginx: builds nginx from the version and patch
# stack in ../rootfs (without 00_drop-alias-root, as Test::Nginx::Socket writes
# "root" into every configuration) with AddressSanitizer, and with the Lua modules
# and libraries build.sh pins: LuaJIT (system malloc, API checks and asserts),
# ngx_devel_kit, lua-nginx-module, stream-lua-nginx-module, lua-resty-core,
# lua-resty-lrucache, lua-resty-lock. Then runs the curated test files of
# lua-nginx-module and stream-lua-nginx-module listed in files.txt and our own
# t/*.t with OpenResty's Test::Nginx::Socket (run.sh).
# Build context: images/nginx.  Runner: distribution/nginx-tests/run-lua-module-tests.sh.

# glibc base: AddressSanitizer does not support musl
FROM ubuntu:24.04@sha256:fe81560990fae86dc4743202b2cb4d3df98d0bcf949173cecef15ce1127ef852

# Test::Nginx::Socket's Perl modules (test-nginx's Makefile.PL) and the build tools
RUN apt-get update \
  && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    build-essential \
    ca-certificates \
    curl \
    iproute2 \
    libcap2-bin \
    libhttp-message-perl \
    libipc-run-perl \
    liblist-moreutils-perl \
    libpcre3-dev \
    libssl-dev \
    libtest-base-perl \
    libtest-longstring-perl \
    libtext-diff-perl \
    liburi-perl \
    libwww-perl \
    patch \
    perl \
    zlib1g-dev \
  && rm -rf /var/lib/apt/lists/*

# OpenResty's test framework, pinned (no release tags since 2019; check:
# https://github.com/openresty/test-nginx/compare/d284bc14196404666a3f377f122bcde94c14ff15...master)
ARG TEST_NGINX_COMMIT=d284bc14196404666a3f377f122bcde94c14ff15
ARG TEST_NGINX_SHA256=8281b4e315d97da8e4c1c27b7b2d1239b790c7723ec66bd0fe5e14986d040dae
RUN curl -fsSL -o /tmp/test-nginx.tar.gz "https://github.com/openresty/test-nginx/archive/${TEST_NGINX_COMMIT}.tar.gz" \
  && echo "${TEST_NGINX_SHA256}  /tmp/test-nginx.tar.gz" | sha256sum -c - \
  && mkdir -p /opt/test-nginx \
  && tar -xzf /tmp/test-nginx.tar.gz -C /opt/test-nginx --strip-components=1 \
  && rm /tmp/test-nginx.tar.gz

COPY rootfs/build.sh /src/rootfs/build.sh
COPY rootfs/patches /src/rootfs/patches
COPY tests-lua/build.sh /src/tests-lua/build.sh
RUN /src/tests-lua/build.sh

COPY tests-lua/run.sh tests-lua/files.txt /src/tests-lua/
COPY tests-lua/t /opt/lua-tests/xbp/t

# ip with cap_net_admin: run.sh's prohibit route for 0.0.0.0/8, as tester (docker run --cap-add NET_ADMIN)
RUN useradd --create-home tester && chown -R tester /opt/lua-tests \
  && setcap cap_net_admin+ep "$(readlink -f "$(command -v ip)")"
USER tester

ENTRYPOINT ["/src/tests-lua/run.sh"]
