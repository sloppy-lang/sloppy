#!/usr/bin/env bash
# Checks the load generator against what's known: `ab` on the same server, and a server that takes a known time to answer.
set -u
guard_seconds=600
. "$(dirname "$0")/../../compiler/tests/guard.sh"
cd "$(dirname "$0")"
build=${BUILD:-$PWD/build}
ulimit -c 0
pid=
trap '[ -n "$pid" ] && kill -KILL $pid 2>/dev/null' EXIT

start() {
    taskset -c 16 prlimit --as=4294967296 "$@" >/dev/null 2>&1 &
    pid=$!
    sleep 1
}
stop() {
    kill -TERM "$pid" 2>/dev/null
    sleep 0.3
    kill -KILL "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
    pid=
}

start "$build/sloppy-server"
for connections in 16 64 256; do
    echo "connections=$connections"
    echo "  loadgen: $(taskset -c 18 "$build/loadgen" -p 18081 -c "$connections" -t 1 -d 5 -w 1 -u /plaintext)"
    echo "  ab -k:   $(taskset -c 18 ab -q -k -c "$connections" -n 500000 http://127.0.0.1:18081/plaintext | awk '/Requests per second/ {printf "rps=%d ", $4} /^ *50%/ {printf "p50_ms=%s ", $2} /^ *99%/ {printf "p99_ms=%s ", $2} /Failed requests/ {printf "failed=%s", $3}')"
done
stop

# A handler that waits 10 ms: 64 connections should make about 6,400 requests a second, each taking a little over 10 ms.
start node --disable-wasm-trap-handler -e 'require("http").createServer((q, s) => setTimeout(() => s.end("x"), 10)).listen(18085, "127.0.0.1")'
echo "10 ms server, 64 connections: $(taskset -c 18 "$build/loadgen" -p 18085 -c 64 -t 1 -d 5 -w 1 -u /)"
stop
