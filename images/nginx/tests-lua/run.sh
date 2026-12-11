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

# Runs the Lua module tests against the nginx build.sh built (Test::Nginx::Socket from test-nginx):
#   run.sh              every file files.txt lists (lua-nginx-module's as http/…, stream-lua's as
#                       stream/…) and our own xbp/*.t
#   run.sh FILE.t ...   only those, verbosely (http/NNN-name.t, stream/NNN-name.t, xbp/name.t)
# Files that fail are re-run once, verbosely; the run fails if any fails again. A sanitizer report in an
# error log fails its test (Test::Nginx::Socket checks the error logs for "AddressSanitizer").

set -o errexit
set -o nounset
set -o pipefail

# The balancer tests connect to 0.0.0.1 and expect connect() to fail at once ([crit], an old kernel's EINVAL).
# Current kernels route 0.0.0.0/8, so the SYN goes to the default gateway and the test times out: a
# prohibit route fails it at once (EACCES, which nginx also logs as [crit]). Connections to 0.0.0.0 itself
# go to loopback before the route lookup. Started as root (run-lua-module-tests.sh: --user root --cap-add
# NET_ADMIN), the script adds the route and runs again as tester, without any capability.
if [[ "$(id -u)" == 0 ]]; then
  ip route add prohibit 0.0.0.0/8 || echo "note: no prohibit route for 0.0.0.0/8; the 0.0.0.1 tests time out"
  export HOME=/home/tester
  exec setpriv --reuid=tester --regid=tester --init-groups --inh-caps=-all --bounding-set=-all -- "$0" "$@"
fi
ip route show type prohibit | grep -q '^prohibit 0.0.0.0/8' ||
  echo "note: no prohibit route for 0.0.0.0/8 (start as root with NET_ADMIN); the 0.0.0.1 tests time out"

export PATH="/opt/nginx/sbin:${PATH}" TEST_NGINX_BINARY=/opt/nginx/sbin/nginx
export LD_LIBRARY_PATH=/opt/luajit/lib
# lua-nginx-module loads resty.core when it creates the Lua VM, from LuaJIT's default path (LUA_PATH)
export LUA_PATH="/opt/lua/?.lua;/opt/lua/?/init.lua;;"
export TEST_NGINX_INIT_BY_LUA="package.path = '/opt/lua/?.lua;' .. package.path"
export ASAN_OPTIONS=${ASAN_OPTIONS:-detect_leaks=0}
export TEST_NGINX_SLEEP=${TEST_NGINX_SLEEP:-0.01} TEST_NGINX_TIMEOUT=${TEST_NGINX_TIMEOUT:-10}
JOBS=${JOBS:-$(( $(nproc) < 8 ? $(nproc) : 8 ))}
# a random port and servroot per test process: Test::Nginx::Socket uses one t/servroot and port 1984 otherwise,
# and parallel files remove each other's servroot and collide on the port
export TEST_NGINX_RANDOMIZE=1
cat /opt/nginx/build-info

prove_in() { # SUITE PROVE-ARGS…: prove in the suite's root (/opt/lua-tests/SUITE, its tests in t/)
  local suite="$1"; shift
  (cd "/opt/lua-tests/${suite}" && prove -I/opt/test-nginx/lib -I/opt/test-nginx/inc -I. "$@")
}
run() { # SUITE FILES… (t/NAME.t): in parallel, the failed ones again verbosely
  # success only on prove's "Result: PASS": a bailout records no failed file, and a rerun of no file
  # ("Files=0") must not pass
  local suite="$1" out="/tmp/prove-$1"; shift
  [ $# -gt 0 ] || return 0
  prove_in "${suite}" -j "${JOBS}" --statefile="/tmp/state-${suite}" --state=save "$@" 2>&1 | tee "${out}.1" || true
  grep -q '^Result: PASS' "${out}.1" && return 0
  echo "re-running the failed files of ${suite} once, verbosely"
  prove_in "${suite}" -v --statefile="/tmp/state-${suite}" --state=failed 2>&1 | tee "${out}.2" || true
  grep -q '^Result: PASS' "${out}.2" && ! grep -q '^Files=0,' "${out}.2"
}

if [[ $# -gt 0 ]]; then
  rc=0
  for f in "$@"; do
    prove_in "${f%%/*}" -v "t/${f#*/}" || rc=1
  done
  exit "${rc}"
fi

declare -A sel=([http]="" [stream]="" [xbp]="")
while read -r f _; do
  d="${f%%/*}"; sel[${d}]+=" t/${f#*/}"
done < <(grep -vE '^\s*(#|$)' /src/tests-lua/files.txt)
for f in /opt/lua-tests/xbp/t/*.t; do sel[xbp]+=" t/$(basename "${f}")"; done
rc=0
for d in http stream xbp; do
  read -r -a files <<<"${sel[${d}]}"
  echo "==> ${d}: ${#files[@]} files"
  run "${d}" "${files[@]}" || rc=1
done
exit "${rc}"
