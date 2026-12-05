#!/usr/bin/env bash
# System calls and context switches per request, on short separate runs that are never part of the tables. It needs run.sh's binaries.
#   ./syscalls.sh                 every server, on /plaintext at 64 connections, one core
#   CORES=16-19 LOAD=20-23 ./syscalls.sh go
set -u -o pipefail
guard_seconds=1800
. "$(dirname "$0")/../../compiler/tests/guard.sh"
cd "$(dirname "$0")"
build=${BUILD:-$PWD/build}
ulimit -c 0
export NODE_ENV=production TMPDIR=$build/tmp XDG_CACHE_HOME=$build/cache
CORES=${CORES:-16}
LOAD=${LOAD:-18-21}
route=${ROUTE:-/plaintext}
connections=${CONNECTIONS:-64}
clang -O2 -Wall -Wextra syscount.c -o "$build/syscount" || exit 1

command_of() {
    case $1 in
    sloppy) echo "$build/sloppy-server" ;;
    c) echo "$build/c-server" ;;
    go) echo "$build/go-server" ;;
    rust) echo "$build/rust-server" ;;
    zig) echo "$build/zig-server" ;;
    bun) echo "bun bun/server.ts" ;;
    node) echo "node --disable-wasm-trap-handler node/server.mjs" ;;
    esac
}
port_of() {
    case $1 in
    sloppy) echo 18081 ;;
    bun) echo 18082 ;;
    node) echo 18083 ;;
    go) echo 18084 ;;
    c) echo 18086 ;;
    rust) echo 18087 ;;
    zig) echo 18088 ;;
    esac
}

pid=
loadgen_pid=
cleanup() {
    [ -n "$loadgen_pid" ] && kill -KILL "$loadgen_pid" 2>/dev/null
    [ -n "$pid" ] && kill -KILL "$pid" 2>/dev/null
    wait 2>/dev/null
}
trap cleanup EXIT

wait_for_port() {
    for _ in $(seq 1 200); do
        (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null && return 0
        sleep 0.05
    done
    echo "nothing answered on port $1" >&2
    return 1
}

# Voluntary and involuntary switches, added up over the threads alive right now.
switches() {
    cat "/proc/$1/task/"*/status 2>/dev/null | awk '/^voluntary_ctxt/ {v += $2} /^nonvoluntary_ctxt/ {n += $2} END {print v + 0, n + 0}'
}

printf 'server\tcores\trps_full_speed\tvoluntary_switches_per_req\tinvoluntary_switches_per_req\trps_traced\tsyscalls_per_req\tbreakdown\n'
for server in "${@:-sloppy c go rust zig bun node}"; do
  for name in $server; do
    port=$(port_of "$name")
    [ -z "$(ss -ltnH "sport = :$port")" ] || { echo "port $port is in use" >&2; exit 1; }

    # At full speed, untraced: only context switches, over two seconds in the middle of the run.
    # shellcheck disable=SC2046
    taskset -c "$CORES" prlimit --as=4294967296 $(command_of "$name") >/dev/null 2>&1 &
    pid=$!
    wait_for_port "$port" || exit 1
    full=$build/syscalls-full.txt
    taskset -c "$LOAD" "$build/loadgen" -p "$port" -c "$connections" -t 4 -d 5 -w 1 -u "$route" >"$full" &
    loadgen_pid=$!
    sleep 2
    read -r -a before < <(switches "$pid")
    sleep 2
    read -r -a after < <(switches "$pid")
    wait "$loadgen_pid"
    loadgen_pid=
    kill -KILL "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
    pid=
    rps=$(sed 's/^rps=\([0-9]*\).*/\1/' "$full")

    # Traced. The tracer is on a core of its own, so it isn't what the server waits behind.
    out=$build/syscalls-$name.txt
    # shellcheck disable=SC2046
    taskset -c "${TRACER:-17}" "$build/syscount" "$out" -- taskset -c "$CORES" $(command_of "$name") >/dev/null 2>&1 &
    pid=$!
    wait_for_port "$port" || exit 1
    traced=$(taskset -c "$LOAD" "$build/loadgen" -p "$port" -c "$connections" -t 4 -d 4 -w 1 -u "$route")
    kill -INT "$pid"
    # It only notices between stops, and the server's always stopping.
    for _ in $(seq 1 50); do
        kill -0 "$pid" 2>/dev/null || break
        sleep 0.1
    done
    kill -KILL "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
    pid=
    traced_rps=$(echo "$traced" | sed 's/^rps=\([0-9]*\).*/\1/')
    # The rate over the warm-up is taken to be the measured one, and start-up's system calls are few against this many requests.
    breakdown=$(sort -rn "$out" | awk -v requests="$((traced_rps * 5))" '$1 / requests >= 0.005 {printf "%s %.3f, ", $2, $1 / requests}')
    per_request=$(awk -v requests="$((traced_rps * 5))" '{total += $1} END {printf "%.2f", total / requests}' "$out")
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$name" "$CORES" "$rps" \
        "$(awk -v a="${after[0]}" -v b="${before[0]}" -v r="$rps" 'BEGIN {printf "%.2f", (a - b) / (r * 2)}')" \
        "$(awk -v a="${after[1]}" -v b="${before[1]}" -v r="$rps" 'BEGIN {printf "%.2f", (a - b) / (r * 2)}')" \
        "$traced_rps" "$per_request" "$breakdown"
  done
done
