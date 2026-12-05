#!/usr/bin/env bash
# `import std/fetch` asking one server for many small responses over HTTP/1.1 and over HTTP/2, to see what sharing a connection is worth. The server is node's, as it has both
# on one port, and each side is pinned to a core of its own. `curl` asks the same, in one process, for something to hold it against.
#   ./h2.sh           five seconds of each, three times, and the middle one of those
#   SERVER_CORE=16 CLIENT_CORE=18 SECS=5 RUNS=3 ./h2.sh
set -u
guard_seconds=900
. "$(dirname "$0")/../../../compiler/tests/guard.sh"
here=$(cd "$(dirname "$0")" && pwd)
cd "$(dirname "$0")/../../../compiler"
ulimit -c 0
if ! command -v node >/dev/null; then
    echo "h2.sh: needs node, for a server with both HTTP/1.1 and HTTP/2"
    exit 1
fi
server_core=${SERVER_CORE:-16}
client_core=${CLIENT_CORE:-18}
seconds=${SECS:-5}
runs=${RUNS:-3}
work=$PWD/build/fetch-bench-h2
rm -rf "$work"
mkdir -p "$work"
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$PWD/build/xdg}
build/sloppy build --release -o "$work/bench" ../benchmarks/http/client/bench.slop || exit 1
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout "$work/key.pem" -out "$work/cert.pem" -days 2 -subj /CN=localhost -addext "subjectAltName=DNS:localhost" 2>/dev/null || exit 1

pid=
trap '[ -n "$pid" ] && kill -KILL "$pid" 2>/dev/null' EXIT
middle() { # runs what it's given `runs` times, each printing a number
    local i
    for i in $(seq 1 "$runs"); do "$@"; done | sort -n | sed -n "$(((runs + 1) / 2))p"
}
fetch_at() { taskset -c "$client_core" "$work/bench" "$@"; }
curl_at() { # a process that asks many times in a row, on one connection, and how long that took
    local count=$1 url=$2 from to i
    shift 2
    for i in $(seq 1 "$count"); do printf 'url = "%s"\noutput = "/dev/null"\n' "$url"; done >"$work/curl.config"
    from=$(date +%s%N)
    taskset -c "$client_core" curl -s "$@" --config "$work/curl.config" >/dev/null
    to=$(date +%s%N)
    echo $((count * 1000000000 / (to - from)))
}

taskset -c "$server_core" node "$here/h2-server.mjs" "$work/key.pem" "$work/cert.pem" >"$work/server.out" 2>&1 &
pid=$!
port=
for _ in $(seq 1 500); do
    port=$(sed -n 's/^port //p' "$work/server.out")
    [ -n "$port" ] && break
    sleep 0.01
done
if [ -z "$port" ]; then
    echo "h2.sh: the server never said its port"
    cat "$work/server.out"
    exit 1
fi
url=https://localhost:$port/
echo "load average: $(cut -d' ' -f1-3 /proc/loadavg)"
for tasks in 1 16 64; do
    echo "HTTP/1.1, $tasks tasks, a connection each: $(middle fetch_at "$url" "$tasks" "$seconds" "$tasks" "$work/cert.pem" http1)"
    echo "HTTP/2, $tasks tasks, one connection: $(middle fetch_at "$url" "$tasks" "$seconds" "$tasks" "$work/cert.pem")"
done
echo "curl --http1.1, one at a time: $(middle curl_at 20000 "$url" --http1.1 --cacert "$work/cert.pem")"
echo "curl --http2, one at a time: $(middle curl_at 20000 "$url" --http2 --cacert "$work/cert.pem")"
kill -TERM "$pid"
wait "$pid"
pid=
