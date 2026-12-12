#!/usr/bin/env bash
# Request bodies over HTTP/1.1 that `maxBodiesHeld` counts, which are read into a block of their own and handed to the request: what comes after one on its
# connection, a client that sends more or less than it said, `Expect: 100-continue`, a budget that turns one away, and a block that can't be had. Over plain
# sockets and TLS, under ASan and UBSan with leak checking, and the refused allocation in --release, as ASan has malloc of its own.
set -u
guard_seconds=300
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
work=$PWD/build/bodies
rm -rf "$work"
mkdir -p "$work"
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$PWD/build/xdg}
export SLOPPY_CHECK_LEAKS=1

test_area="bodies"

build/sloppy build --sanitize -o "$work/server" tests/bodies/server.slop >"$work/build" 2>&1 || { cat "$work/build"; exit 1; }
build/sloppy build --release -o "$work/server-release" tests/bodies/server.slop >"$work/build-release" 2>&1 || { cat "$work/build-release"; exit 1; }
${SLOPPY_CC:-clang} -O1 -shared -fPIC -w tests/bodies/fail.c -o "$work/fail.so" || exit 1
tls_args=()
if command -v openssl >/dev/null; then
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout "$work/key.pem" -out "$work/cert.pem" -days 2 -subj /CN=localhost 2>/dev/null
    tls_args=("$work/cert.pem" "$work/key.pem")
fi

server_pid=
port=
start() { # the server, then its arguments
    : >"$work/out"
    : >"$work/err"
    "$@" >"$work/out" 2>"$work/err" &
    server_pid=$!
    port=
    for _ in $(seq 1 500); do
        port=$(sed -n 's/^port //p' "$work/out")
        [ -n "$port" ] && return
        sleep 0.01
    done
    echo "the server never said its port"
}
stop() { # what to call it: SIGTERM, a clean exit and nothing from the sanitizers, which includes anything leaked
    kill -TERM "$server_pid"
    wait "$server_pid"
    local got=$?
    server_pid=
    if [ "$got" -eq 0 ] && ! grep -q -E 'AddressSanitizer|LeakSanitizer|runtime error' "$work/err"; then
        pass "$1"
    else
        fail "$1 (exit $got)"
        sed -n 1,40p "$work/err"
    fi
}
clean_up() { [ -z "$server_pid" ] || { kill -KILL "$server_pid" 2>/dev/null; wait "$server_pid" 2>/dev/null; }; }
trap clean_up EXIT
client() { timeout 20 python3 -I tests/bodies/client.py "$port" "$@" 2>&1; }

for way in plain tls; do
    if [ "$way" = tls ]; then
        if [ ${#tls_args[@]} -eq 0 ]; then
            skip "tls: there's no openssl to make a certificate"
            continue
        fi
        start "$work/server" 268435456 1000 "${tls_args[@]}"
    else
        start "$work/server" 268435456 1000
    fi
    is "$way: two counted bodies and a GET in one write are each answered, in order, with all of each body and none of what's after it" \
        "200 right"$'\n'"200 right"$'\n'"200 hi" "$(client pipelined "$way")"
    is "$way: a body in pieces, with the next request after its last" "200 right"$'\n'"200 hi" "$(client dribbled "$way")"
    is "$way: more than its length says, and what's past it isn't a request" "200 right"$'\n'"400 "$'\n'"closed" "$(client over "$way")"
    is "$way: less than its length says, then the client goes" "closed" "$(client under-eof "$way")"
    is "$way: less than its length says, then the client waits" "408 " "$(client under-wait "$way")"
    is "$way: 100-continue, then a counted body" "100"$'\n'"200 right" "$(client continue "$way")"
    is "$way: nothing's held once they're over" "200 0" "$(client get "$way" held)"
    stop "$way: it stops cleanly, and nothing leaked"
done

start "$work/server" 150000 2000
is "a budget that a body would go past turns it away, and the one holding it is answered" "503 "$'\n'"200 right" "$(client budget plain)"
is "and nothing's held after" "200 0" "$(client get plain held)"
stop "it stops cleanly after that, and nothing leaked"

# A body of 200000 starts with room for 65536 and doubles: the first block, and then the last, can't be had. One of 50000 has a block of its own size.
for size in 65537 200001; do
    start env LD_PRELOAD="$work/fail.so" BODIES_FAIL_SIZE=$size "$work/server-release" 268435456 1000
    is "a block of $size bytes that can't be had is a 503" "503 " "$(client one plain 200000 short)"
    is "and the server goes on: a GET is answered" "200 hi" "$(client get plain)"
    is "and a body of another size is read" "200 right" "$(client one plain 50000)"
    is "and nothing's held" "200 0" "$(client get plain held)"
    stop "it stops cleanly after a block of $size couldn't be had"
done

rm -rf "$work"
finish_tests
