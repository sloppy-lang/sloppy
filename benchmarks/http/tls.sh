#!/usr/bin/env bash
# TLS against the same server without it, with the same OpenSSL settings wherever there's a choice, and handshakes on their own. About 40 minutes. See README.md.
#   ./tls.sh                everything. results/tls.tsv is rewritten
#   RUNS=1 SECS=3 ./tls.sh  a quick look
#   BUILD=dir               where binaries and every cache go, instead of ./build
#   SERVERS="sloppy c"      only some of them
# Rust and Zig aren't here: neither has a TLS server in its standard library, and these benchmarks don't download anything.
set -u -o pipefail
guard_seconds=7200
. "$(dirname "$0")/../../compiler/tests/guard.sh"
cd "$(dirname "$0")"
here=$PWD
compiler=${COMPILER:-$here/../../compiler}
build=${BUILD:-$here/build}
mkdir -p "$build/tmp" "$build/tls" results
ulimit -c 0

RUNS=${RUNS:-3}
SECS=${SECS:-8}
WARMUP=${WARMUP:-2}
SERVERS=${SERVERS:-sloppy c go bun node}
AS_LIMIT=8589934592 # prlimit --as=8G. It's 4G in run.sh, and 1,024 TLS connections in Go or Node want more
MIN_AVAILABLE_KB=15728640
export NODE_ENV=production TMPDIR=$build/tmp XDG_CACHE_HOME=$build/cache
export GOTOOLCHAIN=local GOPROXY=off GOCACHE=$build/gocache GOPATH=$build/gopath GOTMPDIR=$build/tmp
results=results/tls.tsv
started_pids=

descendants() {
    local pid child
    for pid in "$@"; do
        echo "$pid"
        for child in $(cat "/proc/$pid/task/"*/children 2>/dev/null); do descendants "$child"; done
    done
}
stop_server() {
    [ -n "$started_pids" ] || return 0
    local all pid alive
    # shellcheck disable=SC2086
    all=$(descendants $started_pids)
    # shellcheck disable=SC2086
    kill -TERM $all 2>/dev/null
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        alive=
        for pid in $all; do kill -0 "$pid" 2>/dev/null && alive=1; done
        [ -n "$alive" ] || break
        sleep 0.1
    done
    # shellcheck disable=SC2086
    kill -KILL $all 2>/dev/null
    # shellcheck disable=SC2086
    wait $started_pids 2>/dev/null
    started_pids=
}
trap stop_server EXIT

echo "== building"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout "$build/tls/key.pem" -out "$build/tls/cert.pem" -days 2 -subj /CN=localhost 2>/dev/null || exit 1
(cd "$compiler" && odin build src -out:build/sloppy-release -o:speed) || exit 1
sloppy=$compiler/build/sloppy-release
clang -O2 -g -Wall -Wextra -pthread loadgen.c -o "$build/loadgen-plain" || exit 1
# shellcheck disable=SC2046
clang -O2 -g -Wall -Wextra -pthread -DLOADGEN_TLS loadgen.c $(pkg-config --cflags --libs openssl) -o "$build/loadgen-tls" || exit 1
"$sloppy" build --release -o "$build/sloppy-plain" sloppy/server.slop || exit 1
# A copy, because one that mentions tlsFiles links OpenSSL even if it never calls it, and the plain server should stay what the other tables measure.
sed 's|{ http.cores() } else { 1 })|{ http.cores() } else { 1 }, tls: http.tlsFiles(env.get("TLS_CERT") ?? "", env.get("TLS_KEY") ?? ""))|' sloppy/server.slop >"$build/tls/server.slop"
grep -q tlsFiles "$build/tls/server.slop" || { echo "sloppy/server.slop has changed, so the copy with TLS needs a new sed" >&2; exit 1; }
"$sloppy" build --release -o "$build/sloppy-tls" "$build/tls/server.slop" || exit 1
clang -O2 -g c/server.c -o "$build/c-plain" || exit 1
# shellcheck disable=SC2046
clang -O2 -g -DWITH_TLS c/server.c $(pkg-config --cflags --libs openssl) -o "$build/c-tls" || exit 1
(cd go && go build -trimpath -ldflags="-s -w" -o "$build/go-server" .) || exit 1

command_of() { # server, plain or tls
    case $1 in
    sloppy) echo "$build/sloppy-$2" ;;
    c) echo "$build/c-$2" ;;
    go) echo "$build/go-server" ;;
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
    esac
}
copies_of() { # server, how many cores
    case $1 in
    c | bun) echo "$2" ;;
    *) echo 1 ;;
    esac
}
core_jiffies() {
    awk -v from="${1%%-*}" -v to="${1##*-}" '$1 ~ /^cpu[0-9]/ {n = substr($1, 4) + 0; if (n >= from && n <= to) {idle += $5 + $6; for (i = 2; i <= 9; i++) total += $i}} END {print idle, total}' /proc/stat
}
cpu_jiffies() {
    local pid
    for pid in "$@"; do cat "/proc/$pid/stat" 2>/dev/null; done | awk '{sub(/^.*\) /, ""); user += $12; sys += $13} END {print user + 0, sys + 0}'
}
peak_rss() {
    local pid
    for pid in "$@"; do awk '/VmHWM/ {print $2}' "/proc/$pid/status" 2>/dev/null; done | awk '{total += $1} END {print total + 0}'
}

work_request=$(cat work-body.txt)
work_request="$work_request"$'\n'

# server, plain or tls, server's cores, load's cores, threads, route, connections, run, and what else to tell the load generator
measure() {
    local server=$1 kind=$2 server_cores=$3 load_cores=$4 threads=$5 route=$6 connections=$7 run=$8
    shift 8
    local port args line cpu_a cpu_b server_a server_b load_a load_b rss idle load_idle all copy cores reuse=() tls=()
    port=$(port_of "$server")
    case $route in
    plaintext) args=(-u /plaintext) ;;
    work) args=(-m POST -u /work -b "$work_request") ;;
    esac
    [ "$(awk '/MemAvailable/ {print $2}' /proc/meminfo)" -ge "$MIN_AVAILABLE_KB" ] || { echo "too little memory available: stopping" >&2; exit 1; }
    [ -z "$(ss -ltnH "sport = :$port")" ] || { echo "port $port is in use: stopping" >&2; exit 1; }
    [ "$kind" = plain ] || tls=("TLS_CERT=$build/tls/cert.pem" "TLS_KEY=$build/tls/key.pem")
    cores=$((${server_cores##*-} - ${server_cores%%-*} + 1))
    local start_with
    start_with=$(command_of "$server" "$kind")
    if [ "$cores" -gt 1 ]; then
        reuse=(REUSEPORT=1)
        [ "$server" = node ] && start_with="node --disable-wasm-trap-handler node/cluster.mjs"
    fi
    for copy in $(seq 1 "$(copies_of "$server" "$cores")"); do
        # shellcheck disable=SC2086
        env "${reuse[@]}" "${tls[@]}" taskset -c "$server_cores" prlimit --as=$AS_LIMIT $start_with >"$build/$server.log" 2>&1 &
        started_pids="$started_pids $!"
    done
    for _ in $(seq 1 200); do
        (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null && break
        sleep 0.05
    done
    [ "$cores" -gt 1 ] && sleep 1
    # shellcheck disable=SC2086
    all=$(descendants $started_pids)
    # shellcheck disable=SC2086
    read -r -a cpu_a < <(cpu_jiffies $all)
    read -r -a server_a < <(core_jiffies "$server_cores")
    read -r -a load_a < <(core_jiffies "$load_cores")
    line=$(taskset -c "$load_cores" "$build/loadgen-$kind" -p "$port" -c "$connections" -t "$threads" -d "$SECS" -w "$WARMUP" "${args[@]}" "$@" 2>"$build/load.err")
    [ -n "$line" ] || line="rps=0 p50_us=0 p90_us=0 p99_us=0 p999_us=0 max_us=0 errors=1 non_ok=0"
    # shellcheck disable=SC2086
    read -r -a cpu_b < <(cpu_jiffies $all)
    read -r -a server_b < <(core_jiffies "$server_cores")
    read -r -a load_b < <(core_jiffies "$load_cores")
    # shellcheck disable=SC2086
    rss=$(peak_rss $all)
    idle=$(((server_b[0] - server_a[0]) * 100 / (server_b[1] - server_a[1] + 1)))
    load_idle=$(((load_b[0] - load_a[0]) * 100 / (load_b[1] - load_a[1] + 1)))
    stop_server
    local mode=$kind
    case " $* " in
    *" -R "*) mode=resume ;;
    *" -N "*) mode=handshake ;;
    esac
    printf '%s\t%s\t%s\t%s\t%s\t%s\t' "$server" "$mode" "$server_cores" "$route" "$connections" "$run" >>"$results"
    echo "$line" | awk '{for (i = 1; i <= NF; i++) {split($i, kv, "="); printf "%s\t", kv[2]}}' >>"$results"
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$rss" "$(((cpu_b[0] - cpu_a[0]) * 10))" "$(((cpu_b[1] - cpu_a[1]) * 10))" "$idle" "$(cut -d' ' -f1 /proc/loadavg)" "$load_idle" "$(tr '\n' ' ' <"$build/load.err")" >>"$results"
    echo "$server $mode cores=$server_cores $route c=$connections run=$run: $line rss=${rss}kB idle=$idle% load_idle=$load_idle% $(cat "$build/load.err")"
}

printf 'server\tmode\tcores\troute\tconnections\trun\trps\tp50_us\tp90_us\tp99_us\tp999_us\tmax_us\terrors\tnon_ok\trss_kb\tuser_ms\tsys_ms\tcore_idle_pct\tload_avg\tload_idle_pct\tnote\n' >"$results"

for run in $(seq 1 "$RUNS"); do
    for server in $SERVERS; do
        for route in plaintext work; do
            for kind in plain tls; do
                measure "$server" "$kind" 16 18-21 4 "$route" 64 "$run"
                measure "$server" "$kind" 16-17 18-23 6 "$route" 64 "$run"
            done
        done
        # A new connection for each request. The load generator pays for its side of each too, so it gets far more cores than the server.
        measure "$server" tls 16 18-23 6 plaintext 32 "$run" -N
        measure "$server" tls 16 18-23 6 plaintext 32 "$run" -N -R
        # What a thousand idle-ish connections hold on to.
        measure "$server" plain 16 18-21 4 plaintext 1024 "$run"
        measure "$server" tls 16 18-21 4 plaintext 1024 "$run"
    done
done
echo "done: $results"
