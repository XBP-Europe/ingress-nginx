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

# Runs nginx-tests against the binary built by build-nginx.sh.
#
#   run.sh              the whole pinned suite plus the fork's tests in t/
#   run.sh FILE.t ...   only the given files, verbosely: upstream file names
#                       such as proxy.t, or t/NAME.t for the fork's tests
#
# The patched build has no root or alias directive (00_drop-alias-root.patch).
# When the binary rejects root, this script sets TEST_NGINX_NO_ROOT, so that
# Test::Nginx (nginx-tests-no-root.patch) stops putting "root <testdir>" into
# every HTTP configuration.  Whole-suite runs then skip two kinds of files:
#   - on such a binary, every upstream file whose own configuration uses root
#     or alias, since nginx cannot load it,
#   - the files listed in skip.txt, for the reason given there.
# Files that fail are re-run once, verbosely; the run fails if any of them
# fails again.

set -o errexit
set -o nounset
set -o pipefail

SUITE=${SUITE:-/opt/nginx-tests}
FORK_TESTS=${FORK_TESTS:-/opt/fork-tests}
SKIP_LIST=${SKIP_LIST:-$(dirname "$0")/skip.txt}
# more parallel files means more port collisions between them (each one
# fails with "Address already in use"), so use at most 16 by default
JOBS=${JOBS:-$(( $(nproc) < 16 ? $(nproc) : 16 ))}
export TEST_NGINX_BINARY=${TEST_NGINX_BINARY:-/opt/nginx/sbin/nginx}
# leak reports would fail every file: nginx does not free all memory at exit
export ASAN_OPTIONS=${ASAN_OPTIONS:-detect_leaks=0}
# the UBSan build has these built in (a worker does not see this environment); kept for nginx's
# master and the tools run here
export UBSAN_OPTIONS=${UBSAN_OPTIONS:-print_stacktrace=1:suppressions=/src/tests/ubsan.supp}

cd "${SUITE}"

# Does the binary accept the root directive?  The patched build does not.
probe=$(mktemp -d)
printf 'events {}\nhttp { root html; }\n' > "${probe}/nginx.conf"
if out=$("${TEST_NGINX_BINARY}" -t -q -p "${probe}/" -c nginx.conf \
    -e "${probe}/error.log" -g "pid ${probe}/nginx.pid;" 2>&1); then
  skip_root=no
elif [[ "${out}" == *'unknown directive "root"'* ]]; then
  skip_root=yes
  # nginx-tests-no-root.patch: Test::Nginx then leaves "root" out of its configs
  export TEST_NGINX_NO_ROOT=1
else
  echo "nginx -t failed on a minimal configuration: ${out}" >&2
  exit 4
fi
rm -rf "${probe}"

if [[ $# -gt 0 ]]; then
  files=()
  mods=0
  for f in "$@"; do
    case "${f}" in
      t/*) files+=("${FORK_TESTS}/${f#t/}") ;;
      modsecurity*.t) files+=("/opt/modsecurity-tests/${f}"); mods=1 ;;   # the connector's own
      *) files+=("${f}") ;;
    esac
  done
  # as modsecurity_tests(): the module loaded, no ODR report for its ngx_module_names
  if [[ "${mods}" == 1 ]]; then
    mod="${TEST_NGINX_BINARY%/sbin/nginx}/modules/ngx_http_modsecurity_module.so"
    [[ -f "${mod}" ]] || { echo "no ModSecurity module in this image (MODSECURITY=0)" >&2; exit 2; }
    export TEST_NGINX_GLOBALS="load_module ${mod}; ${TEST_NGINX_GLOBALS:-}"
    export ASAN_OPTIONS="${ASAN_OPTIONS}:detect_odr_violation=0"
  fi
  exec prove -v -I "${SUITE}/lib" "${files[@]}"
fi

"${TEST_NGINX_BINARY}" -V

shopt -s nullglob
declare -A skip=()
if [[ "${skip_root}" == "yes" ]]; then
  echo "root directive rejected by this binary: skipping files that use root or alias"
  for f in $(grep -lE '^\s+(root|alias)\s' ./*.t); do
    skip["${f#./}"]="uses root or alias"
  done
fi
while read -r f reason; do
  skip["${f}"]="${reason}"
done < <(grep -vE '^\s*(#|$)' "${SKIP_LIST}")

files=()
for f in *.t; do
  if [[ -n "${skip[${f}]:-}" ]]; then
    echo "skip ${f}: ${skip[${f}]}"
  else
    files+=("${f}")
  fi
done
files+=("${FORK_TESTS}"/*.t)
echo "running ${#files[@]} files, skipping ${#skip[@]}"

# ModSecurity-nginx's own tests (build-nginx.sh MODSECURITY=1), the module loaded as in the image
modsecurity_tests() {
  local mod="${TEST_NGINX_BINARY%/sbin/nginx}/modules/ngx_http_modsecurity_module.so" mfiles=() f
  [[ -f "${mod}" ]] || return 0
  for f in /opt/modsecurity-tests/*.t; do
    if [[ "${skip_root}" == "yes" ]] && grep -qE '^\s+(root|alias)\s' "${f}"; then
      echo "skip modsecurity test $(basename "${f}"): uses root or alias"
    else
      mfiles+=("${f}")
    fi
  done
  echo "running ${#mfiles[@]} ModSecurity-nginx test files (load_module)"
  # every dynamic module defines its own ngx_module_names as nginx does: an ODR report by design, which
  # nginx's own CI disables as well (detect_odr_violation=0), here only for the runs with the module loaded
  local asan="${ASAN_OPTIONS}:detect_odr_violation=0"
  ASAN_OPTIONS="${asan}" TEST_NGINX_GLOBALS="load_module ${mod}; ${TEST_NGINX_GLOBALS:-}" \
    prove -I "${SUITE}/lib" -j "${JOBS}" "${mfiles[@]}" ||
  ASAN_OPTIONS="${asan}" TEST_NGINX_GLOBALS="load_module ${mod}; ${TEST_NGINX_GLOBALS:-}" prove -v -I "${SUITE}/lib" "${mfiles[@]}"
}

# success only on prove's "Result: PASS": a bailout records no failed file, so the rerun of the failed files
# would run none ("Files=0") and pass
state=$(mktemp)
rc=0
prove -I "${SUITE}/lib" -j "${JOBS}" --statefile="${state}" --state=save "${files[@]}" 2>&1 | tee /tmp/prove.1 || true
if ! grep -q '^Result: PASS' /tmp/prove.1; then
  echo "re-running the failed files once, verbosely, each followed by its error.log without the [debug] lines"
  TEST_NGINX_CATLOG=1 prove -v -I "${SUITE}/lib" --statefile="${state}" --state=failed > /tmp/prove.2 2>&1 || true
  # -a: an error log can hold binary bytes, and grep then printed only "binary file matches"
  grep -avE '^[0-9]{4}/[0-9]{2}/[0-9]{2} [0-9:]{8} \[debug\] ' /tmp/prove.2 || true
  { grep -aq '^Result: PASS' /tmp/prove.2 && ! grep -aq '^Files=0,' /tmp/prove.2; } || rc=1
fi
modsecurity_tests || rc=1
exit "${rc}"
