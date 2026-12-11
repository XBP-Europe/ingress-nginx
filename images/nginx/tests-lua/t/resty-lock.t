# xbp: lua-resty-lock as the image ships it (build.sh's LUA_RESTY_LOCK, v0.10) with the lua-resty-core it
# ships: a lock, a second lock on the same key that times out, the unlock, and the second lock then. Wolfi
# holds lua-resty-lock below 0.10; ours is newer and has to work with our lua-resty-core.
use Test::Nginx::Socket::Lua;

repeat_each(1);
plan tests => repeat_each() * (blocks() * 3);
no_long_string();
run_tests();

__DATA__

=== TEST 1: lock, a second lock times out, unlock, then the second lock
--- http_config
    lua_shared_dict locks 1m;
--- config
    location = /t {
        content_by_lua_block {
            local lock = require "resty.lock"
            local l1 = assert(lock:new("locks", {timeout = 0.1}))
            local l2 = assert(lock:new("locks", {timeout = 0.1}))
            local elapsed, err = l1:lock("k")
            ngx.say("l1: ", elapsed, " ", err)
            elapsed, err = l2:lock("k")
            ngx.say("l2: ", elapsed, " ", err)
            ngx.say("unlock: ", l1:unlock())
            elapsed, err = l2:lock("k")
            ngx.say("l2 again: ", elapsed, " ", err)
            ngx.say("unlock: ", l2:unlock())
        }
    }
--- request
GET /t
--- response_body
l1: 0 nil
l2: nil timeout
unlock: 1
l2 again: 0 nil
unlock: 1
--- no_error_log
[error]
