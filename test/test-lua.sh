#!/bin/bash

# Copyright 2018 The Kubernetes Authors.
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


if [ -n "$DEBUG" ]; then
	set -x
fi

set -o errexit
set -o nounset
set -o pipefail

BUSTED_ARGS="-v --pattern=_test"
RESTY_ARGS=()

# LUA_COVERAGE=1 (distribution/lua-tests/run-lua-tests.sh --coverage): luacov from the .src.rock that script
# put into .lua-coverage/ (pinned and checked there; no download here), line coverage of the controller's Lua
# (not the tests) into luacov.report.out. JIT off: LuaJIT does not run line hooks in compiled traces. luacov
# saves its stats at the end only: periodic saves (tick) open a file while tests have io.open replaced.
if [ "${LUA_COVERAGE:-0}" = 1 ]; then
    luarocks install --deps-mode=none ./.lua-coverage/luacov-*.src.rock > /dev/null
    cat > .luacov <<'LUACOV'
include = { "rootfs/etc/nginx/lua/" }
exclude = { "rootfs/etc/nginx/lua/test/" }
LUACOV
    BUSTED_ARGS+=" --coverage"
    RESTY_ARGS=(-e "jit.off()")
fi

SHDICT_ARGS=(
    "-I" "./rootfs/etc/nginx/lua"
    "--shdict" "configuration_data 5M"
    "--shdict" "certificate_data 16M"
    "--shdict" "certificate_servers 1M"
    "--shdict" "ocsp_response_cache 1M"
    "--shdict" "balancer_ewma 1M"
    "--shdict" "quota_tracker 1M"
    "--shdict" "high_throughput_tracker 1M"
    "--shdict" "balancer_ewma_last_touched_at 1M"
    "--shdict" "balancer_ewma_locks 512k"
    "--shdict" "tcp_udp_configuration_data 5M"
    "./rootfs/etc/nginx/lua/test/run.lua"
)

rc=0
if [ $# -eq 0 ]; then
    resty "${RESTY_ARGS[@]}" "${SHDICT_ARGS[@]}" ./rootfs/etc/nginx/lua/test/ ${BUSTED_ARGS} || rc=$?
else
    resty "${RESTY_ARGS[@]}" "${SHDICT_ARGS[@]}" $@ ${BUSTED_ARGS} || rc=$?
fi
if [ "${LUA_COVERAGE:-0}" = 1 ]; then
    luacov && sed -n '/^Summary/,$p' luacov.report.out
fi
exit "$rc"
