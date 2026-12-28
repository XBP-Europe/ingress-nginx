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
#   - MODSECURITY=1 (the default) also builds libmodsecurity at build.sh's pinned
#     commit (with its libinjection pin; without Lua; instrumented with the same
#     sanitizer), runs its `make check` (MODSECURITY_CHECK=0 skips it), and builds
#     ModSecurity-nginx (build.sh's pinned tarball) as a dynamic module, as in the
#     image; run.sh runs the connector's own tests with it (load_module),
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
MODSECURITY=${MODSECURITY:-1}
MODSECURITY_CHECK=${MODSECURITY_CHECK:-1}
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

# libmodsecurity and its nginx connector, as build.sh pins them
MOD_ARGS=()
MOD_LD=""
if [[ "${MODSECURITY}" == 1 ]]; then
  lib_tag=$(sed -n 's/^export MODSECURITY_LIB_VERSION=//p' "${BUILD_SH}")
  lib_commit=$(sed -n 's/^export MODSECURITY_LIB_COMMIT=//p' "${BUILD_SH}")
  inj_tag=$(sed -n 's/^export MODSECURITY_LIBINJECTION_TAG=//p' "${BUILD_SH}")
  inj_commit=$(sed -n 's/^export MODSECURITY_LIBINJECTION_COMMIT=//p' "${BUILD_SH}")
  conn_ver=$(sed -n 's/^export MODSECURITY_VERSION=//p' "${BUILD_SH}")
  conn_sha=$(awk '/^get_src / { h = $2; getline; if ($0 ~ /ModSecurity-nginx\/archive/) { print h; exit } }' "${BUILD_SH}")
  for v in lib_tag lib_commit inj_tag inj_commit conn_ver conn_sha; do
    [[ -n "${!v}" ]] || { echo "could not read ${v} from ${BUILD_SH}" >&2; exit 3; }
  done
  git clone -q -n https://github.com/owasp-modsecurity/ModSecurity "${BUILD_DIR}/ModSecurity"
  (
    cd "${BUILD_DIR}/ModSecurity"
    git checkout -q "${lib_tag}"
    [[ "$(git rev-parse HEAD)" == "${lib_commit}" ]] || { echo "ModSecurity ${lib_tag} is not ${lib_commit}" >&2; exit 12; }
    git submodule update -q --init --recursive
    git -C others/libinjection fetch -q origin "${inj_commit}" && git -C others/libinjection checkout -q "${inj_commit}"
    [[ "$(git -C others/libinjection rev-parse HEAD)" == "${inj_commit}" ]] || exit 12
    sed -i '/^libinjection_la_CFLAGS = -D LIBINJECTION_VERSION=/d' others/Makefile.am
    grep -q "\"${inj_tag#v}\"" others/libinjection/src/libinjection_sqli.c || exit 12
    sh build.sh > /dev/null
    ./configure --with-pcre --without-lua --disable-doxygen-doc --disable-doxygen-html --disable-examples \
      CFLAGS="-g -O1 -fno-omit-frame-pointer ${SAN_FLAGS}" CXXFLAGS="-g -O1 -fno-omit-frame-pointer ${SAN_FLAGS}" \
      LDFLAGS="${SAN_FLAGS}" > /dev/null
    make -j"$(nproc)" > /dev/null
    make install > /dev/null
    if [[ "${MODSECURITY_CHECK}" == 1 ]]; then
      # leaks are not what this checks (libmodsecurity's unit tests do not free everything)
      ASAN_OPTIONS=detect_leaks=0 make -j"$(nproc)" check > "${PREFIX}-modsecurity-check.log" 2>&1 || {
        # which tests failed (the log's end is passing files and the summary): the files with failed cases, as
        # test/custom-test-driver prints them, "(passed/failed/total): file", and each failed case's result line
        # with its context from the test logs the harness keeps
        echo "libmodsecurity make check: test files with failed cases:"
        sed -E 's/\x1b\[[0-9;]*m//g' "${PREFIX}-modsecurity-check.log" | grep -E '^\( *[0-9]+/ *[1-9][0-9]*/ *[0-9]+\)' || true
        echo "libmodsecurity make check: the failed cases:"
        grep -rh -B 3 -A 12 --include='*.log' '^:test-result: FAIL' . 2>/dev/null | head -150 || true
        grep -E '^# (TOTAL|PASS|FAIL|ERROR|XFAIL|SKIP):' "${PREFIX}-modsecurity-check.log" || true
        echo "libmodsecurity make check failed" >&2; exit 13
      }
      grep -E '^# (TOTAL|PASS|FAIL|ERROR|XFAIL|SKIP):' "${PREFIX}-modsecurity-check.log" || true
      # UBSan reports and goes on (-fsanitize-recover), so a test with a report still passes: a report anywhere
      # fails the check (the test harness keeps each test's output in a .log of its own)
      ub="$(grep -rh --include='*.log' 'runtime error:' . "${PREFIX}-modsecurity-check.log" 2>/dev/null |
        sed -E 's/0x[0-9a-f]+/ADDR/g' | sort | uniq -c | sort -rn || true)"
      if [[ -n "${ub}" ]]; then
        echo "${ub}" | head -20; echo "libmodsecurity make check: undefined behaviour reported" >&2; exit 13
      fi
    fi
  )
  curl -fsSL -o "${BUILD_DIR}/connector.tar.gz" "https://github.com/owasp-modsecurity/ModSecurity-nginx/archive/${conn_ver}.tar.gz"
  echo "${conn_sha}  ${BUILD_DIR}/connector.tar.gz" | sha256sum -c -
  mkdir -p "${BUILD_DIR}/ModSecurity-nginx" /opt/modsecurity-tests
  tar -xzf "${BUILD_DIR}/connector.tar.gz" -C "${BUILD_DIR}/ModSecurity-nginx" --strip-components=1
  cp "${BUILD_DIR}"/ModSecurity-nginx/tests/modsecurity*.t /opt/modsecurity-tests/
  MOD_ARGS=(--add-dynamic-module="${BUILD_DIR}/ModSecurity-nginx")
  # libstdc++ loaded at startup: ASan's __cxa_throw interceptor binds when the process starts, and a C nginx
  # that gets C++ (libmodsecurity) only with the module fails its CHECK on the first exception
  MOD_LD="-Wl,--no-as-needed -lstdc++ -Wl,--as-needed"
fi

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
  "${MOD_ARGS[@]}" \
  --with-cc-opt="-g -O1 -fno-omit-frame-pointer ${SAN_FLAGS} -DNGX_DEBUG_PALLOC=1 -DNGX_DEBUG_MALLOC=1 -Wno-error" \
  --with-ld-opt="${SAN_FLAGS}${UBSAN_OPTS_OBJ:+ ${UBSAN_OPTS_OBJ}} -Wl,-rpath,/usr/local/modsecurity/lib ${MOD_LD}"

make -j"$(nproc)"
[[ "${MODSECURITY}" != 1 ]] || make -j"$(nproc)" modules
make install

printf 'version=%s\nflavor=%s\nsanitizer=%s\npatches=%s\nmodsecurity=%s\n' "${NGINX_VERSION}" "${FLAVOR}" "${SANITIZER}" "${applied}" "${MODSECURITY}" \
  > "${PREFIX}/build-info"
cat "${PREFIX}/build-info"
"${PREFIX}/sbin/nginx" -V

cd /
rm -rf "${BUILD_DIR}"
