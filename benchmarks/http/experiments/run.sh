#!/usr/bin/env bash
# One-off experiments on temporary copies, into ../results/experiments.tsv. None of this changes the benchmark server. About 15 minutes.
#   BUILD=dir COMPILER=dir ./run.sh             needs ../run.sh's binaries in BUILD, and sloppy.patch applied to a copy of the compiler, built as COMPILER/build/sloppy-exp
#   ./run.sh variants scaling pipeline tls      or just some of them
# sloppy.patch is for the compiler of 2 November 2026, and so are the Sloppy variants, `counts` and `scaling`: that one compiled the runtime along with
# each program, with SLOPPY_CC's flags, and now the kit has it compiled already.
set -u -o pipefail
guard_seconds=14400
. "$(dirname "$0")/../../../compiler/tests/guard.sh"
cd "$(dirname "$0")"
here=$PWD
build=${BUILD:-$here/../build}
compiler=${COMPILER:?a copy of the compiler with sloppy.patch applied}
out=$here/../results/experiments.tsv
mkdir -p "$here/../results"
ulimit -c 0
export NODE_ENV=production TMPDIR=$build/tmp XDG_CACHE_HOME=$build/cache
export GOTOOLCHAIN=local GOPROXY=off GOCACHE=$build/gocache GOPATH=$build/gopath GOTMPDIR=$build/tmp
AS_LIMIT=4294967296
MIN_AVAILABLE_KB=15728640
ROUNDS=${ROUNDS:-3}
SECS=${SECS:-5}
exp=$build/exp-bin
mkdir -p "$exp" "$build/tls"
pids=

stop_all() {
    [ -n "$pids" ] || return 0
    # shellcheck disable=SC2086
    kill -KILL $pids 2>/dev/null
    # shellcheck disable=SC2086
    wait $pids 2>/dev/null
    pids=
}
trap stop_all EXIT

wait_for_port() {
    for _ in $(seq 1 200); do
        (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null && return 0
        sleep 0.05
    done
    echo "nothing answered on port $1" >&2
    exit 1
}

core_jiffies() {
    awk -v from="${1%%-*}" -v to="${1##*-}" '$1 ~ /^cpu[0-9]/ {n = substr($1, 4) + 0; if (n >= from && n <= to) {idle += $5 + $6; for (i = 2; i <= 9; i++) total += $i}} END {print idle, total}' /proc/stat
}

# experiment variant run server_cores copies port dir load_cores load_command... -- server_command...
# Each server starts fresh, from dir. The result, idle on the server's cores and peak RSS go in the table.
one() {
    local experiment=$1 variant=$2 run=$3 cores=$4 copies=$5 port=$6 dir=$7 load_cores=$8
    shift 8
    local load=()
    while [ "$1" != "--" ]; do
        load+=("$1")
        shift
    done
    shift
    [ "$(awk '/MemAvailable/ {print $2}' /proc/meminfo)" -ge "$MIN_AVAILABLE_KB" ] || { echo "too little memory available: stopping" >&2; exit 1; }
    [ -z "$(ss -ltnH "sport = :$port")" ] || { echo "port $port is in use: stopping" >&2; exit 1; }
    local copy
    for copy in $(seq 1 "$copies"); do
        (cd "$dir" && exec taskset -c "$cores" prlimit --as=$AS_LIMIT "$@") >/dev/null 2>&1 &
        pids="$pids $!"
    done
    wait_for_port "$port"
    [ "$copies" = 1 ] || sleep 1
    local a b idle line rss=0 pid
    read -r -a a < <(core_jiffies "$cores")
    line=$(taskset -c "$load_cores" "${load[@]}")
    read -r -a b < <(core_jiffies "$cores")
    for pid in $pids; do
        rss=$((rss + $(awk '/VmHWM/ {print $2}' "/proc/$pid/status" 2>/dev/null || echo 0)))
    done
    idle=$(((b[0] - a[0]) * 100 / (b[1] - a[1] + 1)))
    stop_all
    local rps errors
    rps=$(echo "$line" | sed 's/^rps=\([0-9]*\).*/\1/')
    errors=$(echo "$line" | sed -n 's/.*errors=\([0-9]*\).*/\1/p')
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$experiment" "$variant" "$run" "$cores" "$rps" "$idle" "$rss" "$errors" | tee -a "$out"
}

loadgen() { echo "$build/loadgen -p $1 -c ${3:-64} -t ${2:-4} -d $SECS -w 1 -u /plaintext"; }

build_all() {
    local slop=$here/../sloppy/server.slop sloppy=$compiler/build/sloppy-exp
    SLOPPY_CC="clang" "$sloppy" build --release -o "$exp/sloppy-base" "$slop" || exit 1
    SLOPPY_CC="clang -DEXP_SEND" "$sloppy" build --release -o "$exp/sloppy-send" "$slop" || exit 1
    SLOPPY_CC="clang -DEXP_ATOMIC" "$sloppy" build --release -o "$exp/sloppy-atomic" "$slop" || exit 1
    SLOPPY_CC="clang -DEXP_COUNT" "$sloppy" build --release -o "$exp/sloppy-count" "$slop" || exit 1
    clang -O2 c_uring.c -luring -o "$exp/c-uring" || exit 1
    clang -O2 -pthread pipeload.c -o "$exp/pipeload" || exit 1
    # The C server with everything from one read gathered into one write.
    sed -e 's/^    return write(c->fd, out, total) == (ssize_t)total;$/    memcpy(pending + pending_len, out, total); pending_len += total; return true;/' \
        -e 's/^typedef struct Conn {$/static char pending[1 << 20]; static size_t pending_len;\n&/' \
        -e 's/^    if (pos == c->len) {$/    if (pending_len \&\& write(c->fd, pending, pending_len) != (ssize_t)pending_len) return false;\n    pending_len = 0;\n&/' \
        ../c/server.c >"$exp/c_cork.c"
    clang -O2 "$exp/c_cork.c" -o "$exp/c-cork" || exit 1
    (cd tls && go build -trimpath -o "$exp/tls-go" .) || exit 1
    (cd tls/load && go build -trimpath -o "$exp/tls-load" .) || exit 1
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout "$build/tls/key.pem" -out "$build/tls/cert.pem" -days 2 -subj /CN=localhost 2>/dev/null || exit 1
}

# Is any of this worth more than what's already there? Alternating, so drift falls on all of them alike.
variants() {
    local run load
    for run in $(seq 1 "$ROUNDS"); do
        # shellcheck disable=SC2046
        one variants sloppy "$run" 16 1 18081 . 18-21 $(loadgen 18081) -- "$exp/sloppy-base"
        # shellcheck disable=SC2046
        one variants sloppy-send "$run" 16 1 18081 . 18-21 $(loadgen 18081) -- "$exp/sloppy-send"
        # shellcheck disable=SC2046
        one variants sloppy-atomic "$run" 16 1 18081 . 18-21 $(loadgen 18081) -- "$exp/sloppy-atomic"
        # shellcheck disable=SC2046
        one variants c "$run" 16 1 18086 . 18-21 $(loadgen 18086) -- "$build/c-server"
        # shellcheck disable=SC2046
        one variants c-uring "$run" 16 1 18089 . 18-21 $(loadgen 18089) -- "$exp/c-uring"
    done
}

# Allocations and reference counts per response, from the counting build, which exits through atexit on SIGTERM.
counts() {
    local route
    for route in /plaintext /json /users/42 /echo; do
        taskset -c 16 "$exp/sloppy-count" 2>"$build/count.txt" >/dev/null &
        local pid=$!
        wait_for_port 18081
        if [ "$route" = /echo ]; then
            taskset -c 18-21 "$build/loadgen" -p 18081 -c 64 -t 4 -d 2 -w 1 -m POST -u /echo -b "$(printf 'x%.0s' {1..512})" >/dev/null
        else
            taskset -c 18-21 "$build/loadgen" -p 18081 -c 64 -t 4 -d 2 -w 1 -u "$route" >/dev/null
        fi
        kill -TERM "$pid"
        wait "$pid" 2>/dev/null
        echo "counts $route $(tail -1 "$build/count.txt")"
    done
}

# Sloppy as several processes, with SO_REUSEPORT from the patch, and as one, next to C doing the same. The same layouts as the tables.
scaling() {
    local run
    for run in $(seq 1 "$ROUNDS"); do
        # shellcheck disable=SC2046
        EXP_REUSEPORT=1 one scaling sloppy-1p "$run" 16 1 18081 . 18-21 $(loadgen 18081) -- "$exp/sloppy-base"
        # shellcheck disable=SC2046
        EXP_REUSEPORT=1 one scaling sloppy-2p "$run" 16-17 2 18081 . 18-23 $(loadgen 18081 6) -- "$exp/sloppy-base"
        # shellcheck disable=SC2046
        EXP_REUSEPORT=1 one scaling sloppy-4p "$run" 16-19 4 18081 . 20-23 $(loadgen 18081) -- "$exp/sloppy-base"
        # shellcheck disable=SC2046
        REUSEPORT=1 one scaling c-2p "$run" 16-17 2 18086 . 18-23 $(loadgen 18086 6) -- "$build/c-server"
        # shellcheck disable=SC2046
        REUSEPORT=1 one scaling c-4p "$run" 16-19 4 18086 . 20-23 $(loadgen 18086) -- "$build/c-server"
    done
}

# The server and load generator on one CCD, instead of across two as in the one-core table, to see how much of a request is the crossing.
placement() {
    local run server port command
    for run in $(seq 1 "$ROUNDS"); do
        for server in "sloppy 18081 $build/sloppy-server" "c 18086 $build/c-server" "go 18084 $build/go-server" "bun 18082 bun $here/../bun/server.ts"; do
            read -r name port command <<<"$server"
            # shellcheck disable=SC2046,SC2086
            one placement "$name-across" "$run" 16 1 "$port" . 18-21 $(loadgen "$port") -- $command
            # shellcheck disable=SC2046,SC2086
            one placement "$name-same" "$run" 18 1 "$port" . 20-23 $(loadgen "$port") -- $command
        done
    done
}

# 16 requests in one write on each connection.
pipeline() {
    local run server name port command
    for run in $(seq 1 "$ROUNDS"); do
        for server in "sloppy 18081 $build/sloppy-server" "c 18086 $build/c-server" "c-cork 18086 $exp/c-cork" "go 18084 $build/go-server" "bun 18082 bun $here/../bun/server.ts"; do
            read -r name port command <<<"$server"
            # shellcheck disable=SC2086
            one pipeline "$name" "$run" 16 1 "$port" . 18-21 "$exp/pipeload" -p "$port" -c 64 -t 4 -d "$SECS" -w 1 -D 16 -u /plaintext -- $command
        done
    done
}

# Each server against itself, through the same slower Go client. The certificate is ECDSA P-256, and connections are kept alive, so handshakes don't count here.
tls() {
    local run dir=$build/tls connections
    for run in $(seq 1 "$ROUNDS"); do
        for connections in 64; do
            one tls go-plain "$run" 16 1 18090 "$dir" 18-21 "$exp/tls-load" -addr 127.0.0.1:18090 -mode plain -c "$connections" -d "$SECS" -- "$exp/tls-go"
            one tls go-tls "$run" 16 1 18091 "$dir" 18-21 "$exp/tls-load" -addr 127.0.0.1:18091 -mode tls -c "$connections" -d "$SECS" -- "$exp/tls-go"
            one tls go-h2 "$run" 16 1 18091 "$dir" 18-21 "$exp/tls-load" -addr 127.0.0.1:18091 -mode h2 -c "$connections" -d "$SECS" -- "$exp/tls-go"
            one tls go-h2-16streams "$run" 16 1 18091 "$dir" 18-21 "$exp/tls-load" -addr 127.0.0.1:18091 -mode h2 -c 8 -streams 16 -d "$SECS" -- "$exp/tls-go"
            one tls bun-plain "$run" 16 1 18092 "$dir" 18-21 "$exp/tls-load" -addr 127.0.0.1:18092 -mode plain -c "$connections" -d "$SECS" -- bun "$here/tls/bun.ts"
            one tls bun-tls "$run" 16 1 18093 "$dir" 18-21 "$exp/tls-load" -addr 127.0.0.1:18093 -mode tls -c "$connections" -d "$SECS" -- bun "$here/tls/bun.ts"
            one tls sloppy-plain "$run" 16 1 18081 "$dir" 18-21 "$exp/tls-load" -addr 127.0.0.1:18081 -mode plain -c "$connections" -d "$SECS" -- "$build/sloppy-server"
            one tls c-plain "$run" 16 1 18086 "$dir" 18-21 "$exp/tls-load" -addr 127.0.0.1:18086 -mode plain -c "$connections" -d "$SECS" -- "$build/c-server"
        done
    done
    # What each connection costs to hold under TLS, and to set up.
    one tls-memory bun-plain-1024 1 16 1 18092 "$dir" 18-21 "$exp/tls-load" -addr 127.0.0.1:18092 -mode plain -c 1024 -d 3 -- bun "$here/tls/bun.ts"
    one tls-memory bun-tls-1024 1 16 1 18093 "$dir" 18-21 "$exp/tls-load" -addr 127.0.0.1:18093 -mode tls -c 1024 -d 3 -- bun "$here/tls/bun.ts"
    one tls-memory go-plain-1024 1 16 1 18090 "$dir" 18-21 "$exp/tls-load" -addr 127.0.0.1:18090 -mode plain -c 1024 -d 3 -- "$exp/tls-go"
    one tls-memory go-tls-1024 1 16 1 18091 "$dir" 18-21 "$exp/tls-load" -addr 127.0.0.1:18091 -mode tls -c 1024 -d 3 -- "$exp/tls-go"
    one tls-memory go-h2-1024 1 16 1 18091 "$dir" 18-21 "$exp/tls-load" -addr 127.0.0.1:18091 -mode h2 -c 1024 -d 3 -- "$exp/tls-go"
    echo "== openssl speed, on one core"
    taskset -c 16 openssl speed -seconds 2 ecdsap256 ecdhx25519 rsa2048 2>/dev/null | tail -8
    taskset -c 16 openssl speed -seconds 2 -bytes 256 -evp aes-128-gcm 2>/dev/null | tail -2
    taskset -c 16 openssl speed -seconds 2 -bytes 4096 -evp aes-128-gcm 2>/dev/null | tail -2
}

if [ ! -s "$out" ]; then
    printf 'experiment\tvariant\trun\tcores\trps\tcore_idle_pct\trss_kb\terrors\n' >"$out"
fi
build_all
for what in "${@:-variants}"; do
    case $what in
    all) variants; counts; scaling; placement; pipeline; tls ;;
    *) $what ;;
    esac
done
