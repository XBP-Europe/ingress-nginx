#!/bin/bash

# Copyright 2026 The Kubernetes Authors.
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

# Builds the nginx binary that the nginx-tests suite runs against.
#
# The nginx version, its sha256, the patch loop and the core configure flags
# are read from rootfs/build.sh, so the test binary follows the base image:
# same source tarball, same patch stack, same core and bundled modules.  It
# differs on purpose in three ways:
#
#   - the third-party modules (Lua, ModSecurity, njs, ...) are left out; the
#     tests exercise nginx itself,
#   - it is built with AddressSanitizer, NGX_DEBUG_PALLOC (every pool
#     allocation becomes its own malloc, so overruns inside pools are seen)
#     and NGX_DEBUG_MALLOC (ngx_alloc'ed memory is filled with 0xA5, so a read
#     of memory never written shows as garbage, not as lucky zeroes), as in
#     nginx's own CI, and Test::Nginx fails a test file on any sanitizer
#     report in its log,
#   - FLAVOR=pristine skips the patch stack, to compare with stock nginx,
#   - SANITIZER=ubsan builds with UndefinedBehaviorSanitizer instead of
#     AddressSanitizer (-fsanitize=undefined without the alignment check; a
#     report is logged and the process continues, and Test::Nginx fails the
#     file on its "runtime error:" line: nginx-tests-sanitizer-check.patch;
#     the suppressions of stock nginx in ubsan.supp, built into the binary).

set -o errexit
set -o nounset
set -o pipefail

ROOTFS=${ROOTFS:-/src/rootfs}
PREFIX=${PREFIX:-/opt/nginx}
FLAVOR=${FLAVOR:-patched}
SANITIZER=${SANITIZER:-asan}
BUILD_SH="${ROOTFS}/build.sh"

case "${FLAVOR}" in
  patched|pristine) ;;
  *) echo "FLAVOR must be patched or pristine, not '${FLAVOR}'" >&2; exit 2 ;;
esac
case "${SANITIZER}" in
  asan) SAN_FLAGS="-fsanitize=address" ;;
  # every check reports and continues (a report fails the test file: nginx-tests-sanitizer-check.patch), so one
  # report does not end the worker and hide the rest. Without two checks: alignment (nginx reads and writes
  # integers unaligned on purpose where the CPU allows it, NGX_HAVE_NONALIGNED on x86: ngx_str3_cmp,
  # ngx_http_v2_write_uint32, ngx_quic_parse_uint32) and nonnull-attribute (memcpy/memcmp of an empty
  # string, NULL data and length 0, all over nginx: undefined before C2y, which defines it (N3322), and
  # harmless; a NULL with a length crashes anyway)
  ubsan) SAN_FLAGS="-fsanitize=undefined -fno-sanitize=alignment,nonnull-attribute -fsanitize-recover=undefined" ;;
  *) echo "SANITIZER must be asan or ubsan, not '${SANITIZER}'" >&2; exit 2 ;;
esac

NGINX_VERSION=$(sed -n 's/^export NGINX_VERSION=//p' "${BUILD_SH}")
NGINX_SHA256=$(awk '/^get_src / { h = $2; getline; if ($0 ~ /nginx\.org\/download\/nginx-/) { print h; exit } }' "${BUILD_SH}")
WITH_FLAGS=
eval "$(sed -n '/^WITH_FLAGS="/,/"$/p' "${BUILD_SH}")"
WITHOUT_FLAGS=$(grep -oE -- '--without-[a-z0-9_]+' "${BUILD_SH}" | tr '\n' ' ')

if [[ -z "${NGINX_VERSION}" || -z "${NGINX_SHA256}" || -z "${WITH_FLAGS}" || -z "${WITHOUT_FLAGS}" ]]; then
  echo "could not read the nginx version, sha256 or configure flags from ${BUILD_SH}" >&2
  exit 3
fi

# same architecture rule as build.sh
if [[ "$(uname -m)" != "aarch64" ]]; then
  WITH_FLAGS+=" --with-file-aio"
fi

BUILD_DIR=$(mktemp -d)
cd "${BUILD_DIR}"

curl -fsSL -o nginx.tar.gz "https://nginx.org/download/nginx-${NGINX_VERSION}.tar.gz"
echo "${NGINX_SHA256}  nginx.tar.gz" | sha256sum -c -
tar -xzf nginx.tar.gz
cd "nginx-${NGINX_VERSION}"

applied=0
if [[ "${FLAVOR}" == "patched" ]]; then
  # same order and -p rule as the patch loop in build.sh
  for p in "${ROOTFS}"/patches/*; do
    PATCH="${p##*/}"
    echo "Patch: ${PATCH}"
    if [[ "${PATCH}" == *.txt ]]; then
      patch -p0 < "${ROOTFS}/patches/${PATCH}"
    else
      patch -p1 < "${ROOTFS}/patches/${PATCH}"
    fi
    applied=$((applied + 1))
  done
fi

# The UBSan options built into the binary (__ubsan_default_options): UBSan reads
# UBSAN_OPTIONS at its first report, and by then nginx has given its workers an
# environment of their own (TZ and the env directives), so the stack traces and
# the suppressions of run.sh's UBSAN_OPTIONS never applied in a worker.
UBSAN_OPTS_OBJ=
if [[ "${SANITIZER}" == ubsan ]]; then
  UBSAN_OPTS_OBJ="${BUILD_DIR}/ubsan-options.o"
  printf '%s\n' 'const char *__ubsan_default_options(void);' \
    'const char *__ubsan_default_options(void) { return "print_stacktrace=1:suppressions=/src/tests/ubsan.supp"; }' \
    > "${BUILD_DIR}/ubsan-options.c"
  cc -c -o "${UBSAN_OPTS_OBJ}" "${BUILD_DIR}/ubsan-options.c"
fi

# -Wno-error: the patch stack drops -Werror (18_*no_Werror.patch); do the same
# for the pristine build so both flavors compile with the same warnings.
./configure \
  --prefix="${PREFIX}" \
  ${WITH_FLAGS} \
  ${WITHOUT_FLAGS} \
  --with-cc-opt="-g -O1 -fno-omit-frame-pointer ${SAN_FLAGS} -DNGX_DEBUG_PALLOC=1 -DNGX_DEBUG_MALLOC=1 -Wno-error" \
  --with-ld-opt="${SAN_FLAGS}${UBSAN_OPTS_OBJ:+ ${UBSAN_OPTS_OBJ}}"

make -j"$(nproc)"
make install

printf 'version=%s\nflavor=%s\nsanitizer=%s\npatches=%s\n' "${NGINX_VERSION}" "${FLAVOR}" "${SANITIZER}" "${applied}" \
  > "${PREFIX}/build-info"
cat "${PREFIX}/build-info"
"${PREFIX}/sbin/nginx" -V

cd /
rm -rf "${BUILD_DIR}"
