#!/usr/bin/env bash
# What `import std/otel` costs: its calls, a request with `ab -k` from a core of its own, the middle of three runs, and what's linked. Against tests/otel/collector.slop on another core, told not to read it.
#   ./run.sh
#   SERVER_CORE=16 CLIENT_CORE=18 COLLECTOR_CORE=20 REQUESTS=500000 ./run.sh
set -u
guard_seconds=900
. "$(dirname "$0")/../../compiler/tests/guard.sh"
cd "$(dirname "$0")/../../compiler"
ulimit -c 0
server_core=${SERVER_CORE:-16}
client_core=${CLIENT_CORE:-18}
collector_core=${COLLECTOR_CORE:-20}
requests=${REQUESTS:-500000}
work=$PWD/build/otel-bench
rm -rf "$work"
mkdir -p "$work"
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$PWD/build/xdg}
for name in otel server server_log plain sql sql_plain; do
    build/sloppy build --release -o "$work/$name" "../benchmarks/otel/$name.slop" || exit 1
done
build/sloppy build --release -o "$work/collector" tests/otel/collector.slop || exit 1
pids=()
clean_up() {
    for pid in ${pids[@]+"${pids[@]}"}; do kill -KILL "$pid" 2>/dev/null; done
    wait 2>/dev/null
}
trap clean_up EXIT

MODE=quiet taskset -c "$collector_core" "$work/collector" >"$work/collector.out" 2>/dev/null &
pids+=("$!")
for _ in $(seq 1 200); do
    grep -q '^port ' "$work/collector.out" && break
    sleep 0.01
done
export OTEL_EXPORTER_OTLP_ENDPOINT=http://127.0.0.1:$(sed -n 's/^port //p' "$work/collector.out")

echo "## Calls"
taskset -c "$server_core" "$work/otel" 2>&1

echo
echo "## A request, with \`ab -k -c 64\`, $requests of them"
serve() { # what to call it, then what to run
    local name=$1 runs=() pid out
    shift
    taskset -c "$server_core" "$@" >/dev/null 2>"$work/server.err" &
    pid=$!
    for _ in $(seq 1 200); do
        curl -fsS --noproxy '*' -o /dev/null --max-time 1 http://127.0.0.1:8091/plaintext 2>/dev/null && break
        sleep 0.01
    done
    for _ in 1 2 3; do
        out=$(taskset -c "$client_core" ab -q -k -c 64 -n "$requests" http://127.0.0.1:8091/plaintext)
        runs+=("$(echo "$out" | awk '/Requests per second/ { printf "%d\n", $4 }')")
    done
    kill -TERM "$pid"
    wait "$pid"
    echo "$name: $(printf '%s\n' "${runs[@]}" | sort -n | sed -n 2p) requests a second, of ${runs[*]}. $(tail -1 "$work/server.err")"
}
serve "no import otel" "$work/plain"
serve "import otel, with no run" "$work/server" off
serve "in run" "$work/server" on
serve "in run, with log" "$work/server_log" collector
serve "in run, with log, and on the console" "$work/server_log" console

echo
echo "## A statement on SQLite in memory, as little as one can cost"
taskset -c "$server_core" "$work/sql_plain" 2>&1
taskset -c "$server_core" "$work/sql" 2>&1

echo
echo "## What's linked, stripped by --release"
ls -l "$work/plain" "$work/server" "$work/server_log" | awk '{ print $5, $NF }'
