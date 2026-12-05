#!/usr/bin/env bash
# `import std/fetch` against the benchmark server, on /plaintext, next to `curl` and `ab`, with each pinned to a core of its own. Over TLS, it's the server in tests/tls, with a certificate made here.
#   ./run.sh           five seconds of each, three times, and the middle one of those
#   SERVER_CORE=16 CLIENT_CORE=18 SECS=5 RUNS=3 ./run.sh
set -u
guard_seconds=900
. "$(dirname "$0")/../../../compiler/tests/guard.sh"
cd "$(dirname "$0")/../../../compiler"
ulimit -c 0
server_core=${SERVER_CORE:-16}
client_core=${CLIENT_CORE:-18}
seconds=${SECS:-5}
runs=${RUNS:-3}
work=$PWD/build/fetch-bench
rm -rf "$work"
mkdir -p "$work"
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$PWD/build/xdg}
build/sloppy build --release -o "$work/server" ../benchmarks/http/sloppy/server.slop || exit 1
build/sloppy build --release -o "$work/tls-server" tests/tls/server.slop || exit 1
build/sloppy build --release -o "$work/bench" ../benchmarks/http/client/bench.slop || exit 1
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout "$work/key.pem" -out "$work/cert.pem" -days 2 -subj /CN=localhost -addext "subjectAltName=DNS:localhost" 2>/dev/null || exit 1

pid=
trap '[ -n "$pid" ] && kill -KILL "$pid" 2>/dev/null' EXIT
middle() { # runs what it's given `runs` times, each printing a number
    local i
    for i in $(seq 1 "$runs"); do "$@"; done | sort -n | sed -n "$(((runs + 1) / 2))p"
}
fetch_at() { taskset -c "$client_core" "$work/bench" "$@"; }
ab_at() { taskset -c "$client_core" ab -q "$@" | awk '/Requests per second/ { printf "%d\n", $4 }'; }
curl_at() { # a process that asks many times in a row, on one connection, and how long that took
    local count=$1 url=$2 from to i
    shift 2
    for i in $(seq 1 "$count"); do printf 'url = "%s"\noutput = "/dev/null"\n' "$url"; done >"$work/curl.config"
    from=$(date +%s%N)
    taskset -c "$client_core" curl -s "$@" --config "$work/curl.config" >/dev/null
    to=$(date +%s%N)
    echo $((count * 1000000000 / (to - from)))
}
curl_each() { # a new process for each, which is what it costs from a shell
    local count=$1 url=$2 from to i
    from=$(date +%s%N)
    for i in $(seq 1 "$count"); do taskset -c "$client_core" curl -s -o /dev/null "$url"; done
    to=$(date +%s%N)
    echo $((count * 1000000000 / (to - from)))
}

taskset -c "$server_core" "$work/server" >/dev/null 2>&1 &
pid=$!
sleep 0.5
url=http://127.0.0.1:18081/plaintext
for tasks in 1 16 64; do echo "fetch, kept, $tasks tasks: $(middle fetch_at "$url" "$tasks" "$seconds")"; done
echo "fetch, a new connection each time, 1 task: $(middle fetch_at "$url" 1 "$seconds" 0)"
echo "curl, kept, one process: $(middle curl_at 100000 "$url")"
echo "curl, a new process each time: $(middle curl_each 2000 "$url")"
for tasks in 1 16 64; do echo "ab -k, $tasks connections: $(middle ab_at -k -c "$tasks" -n 500000 "$url")"; done
echo "ab, a new connection each time: $(middle ab_at -c 1 -n 50000 "$url")"
kill -TERM "$pid"
wait "$pid"

taskset -c "$server_core" "$work/tls-server" "$work/cert.pem" "$work/key.pem" 1 10000 4096 1000 >"$work/tls.out" 2>&1 &
pid=$!
for _ in $(seq 1 500); do
    port=$(sed -n 's/^port //p' "$work/tls.out")
    [ -n "$port" ] && break
    sleep 0.01
done
secure=https://localhost:$port/hello
echo "fetch over TLS, kept, 1 task: $(middle fetch_at "$secure" 1 "$seconds" 1 "$work/cert.pem")"
echo "fetch over TLS, kept, 16 tasks: $(middle fetch_at "$secure" 16 "$seconds" 16 "$work/cert.pem")"
echo "fetch over TLS, a new connection each time: $(middle fetch_at "$secure" 1 "$seconds" 0 "$work/cert.pem")"
echo "curl over TLS, kept, one process: $(middle curl_at 50000 "$secure" --cacert "$work/cert.pem")"
kill -TERM "$pid"
wait "$pid"
pid=
