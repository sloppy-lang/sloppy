#!/usr/bin/env bash
# One response of N rows at a time, from a server pinned to one core, read by curl on another, which doesn't decompress: run.sh [ROWS] [ROUNDS].
set -u
here=$(cd "$(dirname "$0")" && pwd)
build=${BUILD:-$here/build}
sloppy=${SLOPPY:-$here/../../../compiler/build/sloppy-fast}
rows=${1:-300000}
rounds=${2:-5}
core=${CORE:-16}
client=${CLIENT_CORE:-18}
port=${PORT:-8091}
mkdir -p "$build"
"$sloppy" build --release -o "$build/sloppy-server" "$here/server.slop" || exit 1
(cd "$here" && go build -o "$build/go-server" server.go) || exit 1

pid=
trap '[ -n "$pid" ] && kill -KILL $pid 2>/dev/null' EXIT

measure() { # NAME PATH: the quickest of the rounds
    local best=999999 size=0 line took
    for _ in $(seq "$rounds"); do
        line=$(taskset -c "$client" curl -s -o /dev/null -H 'Accept-Encoding: gzip' -w '%{time_total} %{size_download}' "http://127.0.0.1:$port$2?n=$rows")
        took=${line% *}
        size=${line#* }
        best=$(python3 -c "print(min($best, $took))")
    done
    python3 -c "print(f'%-16s %-7s %8.1f ms %10d bytes %8.1f MB/s of output' % ('$1', '$2', $best * 1000, $size, $size / 1e6 / $best))"
}

serve() { # NAME COMMAND...
    local name=$1
    shift
    taskset -c "$core" systemd-run --user --scope --quiet -p MemoryMax=2G -p MemorySwapMax=0 "$@" "$port" >/dev/null 2>&1 &
    pid=$!
    for _ in $(seq 100); do
        curl -s -o /dev/null "http://127.0.0.1:$port/plain?n=1" && break
        sleep 0.05
    done
    measure "$name" /plain
    measure "$name" /rows
    kill -TERM "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
    pkill -KILL -f "$build/.*-server $port" 2>/dev/null
    pid=
    sleep 0.2
}

serve sloppy "$build/sloppy-server"
serve go "$build/go-server"
serve node node "$here/server.mjs"
serve bun bun "$here/server.mjs"
