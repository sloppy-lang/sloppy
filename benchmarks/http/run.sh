#!/usr/bin/env bash
# Builds the servers and measures them. Takes about 45 minutes, with everything pinned to cores 16-23. See README.md.
#   ./run.sh                everything, appending nothing: results/ is rewritten
#   ROUTES="plaintext json param echo work" CONNECTIONS="64 256 1024" ./run.sh   all of it on one core, which is about 100 minutes
#   RUNS=1 SECS=3 ./run.sh  a quick look
#   BUILD=dir               where binaries and every cache go, instead of ./build
#   COMPILER=dir            the compiler to build, instead of ../../compiler
#   ZIG=path                a real Zig 0.15.2, instead of looking for one
#   VERSIONS=dir            earlier builds of the Sloppy server as dir/server-NAME, which ONE_CORE can name as sloppy-at-NAME, to take turns with each other
#   RESULTS=dir             where the results go, instead of ./results
set -u -o pipefail
guard_seconds=14400
. "$(dirname "$0")/../../compiler/tests/guard.sh"
cd "$(dirname "$0")"
here=$PWD
compiler=${COMPILER:-$here/../../compiler}
build=${BUILD:-$here/build}
export RESULTS=${RESULTS:-results}
mkdir -p "$build/tmp" "$RESULTS"
ulimit -c 0

RUNS=${RUNS:-3}
SECS=${SECS:-8}        # measured, after WARMUP
WARMUP=${WARMUP:-2}
CONNECTIONS=${CONNECTIONS:-64 256}
ROUTES=${ROUTES:-plaintext work}
AS_LIMIT=4294967296    # prlimit --as=4G on every server
MIN_AVAILABLE_KB=15728640  # 15 GiB
ONE_CORE=${ONE_CORE:-sloppy c go rust zig bun node}
FOUR_CORES=${FOUR_CORES-sloppy-mp c-mp go rust zig bun-mp node-mp}
TWO_CORES=${TWO_CORES-sloppy-mp c-mp go rust zig bun-mp node-mp}
ONE_CCD=${ONE_CCD-sloppy-mp c-mp go rust zig bun-mp node-mp}
export NODE_ENV=production
export TMPDIR=$build/tmp
export XDG_CACHE_HOME=$build/cache
# Only what's on this machine: no toolchain downloads, no modules, and every cache inside $build.
export GOTOOLCHAIN=local GOPROXY=off GOCACHE=$build/gocache GOPATH=$build/gopath GOTMPDIR=$build/tmp
export CARGO_HOME=$build/cargo CARGO_TARGET_DIR=$build/rust-target CARGO_NET_OFFLINE=true
export ZIG_GLOBAL_CACHE_DIR=$build/zig-global ZIG_LOCAL_CACHE_DIR=$build/zig-local

results=$RESULTS/runs.tsv
info=$RESULTS/build.tsv
started_pids=

# Every process under the ones started here, which for node:cluster means its workers.
descendants() {
    local pid child
    for pid in "$@"; do
        echo "$pid"
        for child in $(cat "/proc/$pid/task/"*/children 2>/dev/null); do
            descendants "$child"
        done
    done
}

# Only ever the exact PIDs this script started, and their children.
stop_server() {
    [ -n "$started_pids" ] || return 0
    local all pid
    # shellcheck disable=SC2086
    all=$(descendants $started_pids)
    # shellcheck disable=SC2086
    kill -TERM $all 2>/dev/null
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        local alive=
        for pid in $all; do
            kill -0 "$pid" 2>/dev/null && alive=1
        done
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

command_of() {
    case $1 in
    sloppy | sloppy-mp) echo "$build/sloppy-server" ;;
    sloppy-at-*) echo "$VERSIONS/server-${1#sloppy-at-}" ;;
    c | c-mp) echo "$build/c-server" ;;
    go) echo "$build/go-server" ;;
    rust) echo "$build/rust-server" ;;
    zig) echo "$build/zig-server" ;;
    bun | bun-mp) echo "bun bun/server.ts" ;;
    # Node's WebAssembly reserves more address space than the cap allows, and this flag is what its docs say to use under one.
    # node:http's parser is native, so this doesn't touch what's measured. Workers inherit it.
    node) echo "node --disable-wasm-trap-handler node/server.mjs" ;;
    node-mp) echo "node --disable-wasm-trap-handler node/cluster.mjs" ;;
    esac
}

port_of() {
    case $1 in
    sloppy | sloppy-mp | sloppy-at-*) echo 18081 ;;
    bun | bun-mp) echo 18082 ;;
    node | node-mp) echo 18083 ;;
    go) echo 18084 ;;
    c | c-mp) echo 18086 ;;
    rust) echo 18087 ;;
    zig) echo 18088 ;;
    esac
}

# How many processes to start by hand: one per core for the -mp servers that share the port with SO_REUSEPORT. node-mp and sloppy-mp start their own workers.
copies_of() {
    case $1 in
    c-mp | bun-mp) echo $((${2##*-} - ${2%%-*} + 1)) ;;
    *) echo 1 ;;
    esac
}

check_memory() {
    local available
    available=$(awk '/MemAvailable/ {print $2}' /proc/meminfo)
    if [ "$available" -lt "$MIN_AVAILABLE_KB" ]; then
        echo "only ${available} kB of memory available: stopping" >&2
        exit 1
    fi
}

# Something else on this port would answer in the server's place.
check_port_free() {
    if [ -n "$(ss -ltnH "sport = :$1")" ]; then
        echo "port $1 is already in use: stopping" >&2
        exit 1
    fi
}

now_ms() { echo $(($(date +%s%N) / 1000000)); }

# Echoes milliseconds, and leaves the command's own output out of it.
timed() {
    local from to
    from=$(now_ms)
    "$@" >/dev/null 2>&1 || echo "failed: $*" >&2
    to=$(now_ms)
    echo $((to - from))
}

# anyzig, which is what's on PATH here, picks a version and downloads it if it's missing, and it looks in XDG_CACHE_HOME. So this looks for the real
# compiler it has already fetched, and without one Zig is skipped rather than downloaded.
find_zig() {
    local candidate
    if [ -n "${ZIG:-}" ]; then
        echo "$ZIG"
        return
    fi
    for candidate in "$HOME"/.cache/zig/p/*/zig; do
        if [ -x "$candidate" ] && [ "$("$candidate" version 2>/dev/null)" = 0.15.2 ]; then
            echo "$candidate"
            return
        fi
    done
}

needed_by() {
    case $1 in
    sloppy | sloppy-mp | sloppy-at-* | c | c-mp) echo clang ;;
    go) echo go ;;
    rust) echo cargo ;;
    zig) echo "${zig:-zig-0.15.2}" ;;
    bun | bun-mp) echo bun ;;
    node | node-mp) echo node ;;
    esac
}

available_only() {
    local server out=
    for server in "$@"; do
        if command -v "$(needed_by "$server")" >/dev/null; then
            out="$out $server"
        else
            echo "$(needed_by "$server") isn't here, so $server is skipped and NOT measured" >&2
        fi
    done
    echo "$out"
}

echo "== building"
zig=$(find_zig)
(cd "$compiler" && odin build src -out:build/sloppy-release -o:speed) || exit 1
sloppy=$compiler/build/sloppy-release
clang -O2 -g -Wall -Wextra -pthread loadgen.c -o "$build/loadgen" || exit 1

# A clean build has no caches. A rebuild is after changing a string in a copy of the source, with the caches from the clean build, since a comment isn't
# enough: Go reuses its link when the object comes out the same. So the Go, Rust and Zig clean builds include whatever part of their standard library they compile.
changed=$build/changed
rm -rf "$changed"
mkdir -p "$changed"
cp -r sloppy c go rust zig "$changed/"
for source in sloppy/server.slop c/server.c go/server.go rust/src/main.rs zig/server.zig; do
    sed -i 's/Hello, World!/Hello, Planet!/' "$changed/$source"
done

stripped_size() {
    cp "$1" "$1.stripped"
    strip "$1.stripped"
    stat -c %s "$1.stripped"
    rm -f "$1.stripped"
}

rm -rf "$XDG_CACHE_HOME"
# `-g` because profile.sh reads its symbols. stripped_size is what a build without it comes to.
sloppy_cold=$(timed "$sloppy" build --release -g -o "$build/sloppy-server" sloppy/server.slop)
sloppy_warm=$(timed "$sloppy" build --release -g -o "$build/sloppy-changed" "$changed/sloppy/server.slop")
[ -x "$build/sloppy-server" ] || exit 1
c_cold=$(timed clang -O2 -g c/server.c -o "$build/c-server")
c_warm=$(timed clang -O2 -g "$changed/c/server.c" -o "$build/c-changed")
bun_build=$(timed bun build --compile bun/server.ts --outfile "$build/bun-server")
{
    printf 'server\tbuild_ms\twarm_build_ms\tsize_bytes\tstripped_bytes\tnote\n'
    printf 'sloppy\t%s\t%s\t%s\t%s\tdynamically linked to libc\n' "$sloppy_cold" "$sloppy_warm" "$(stat -c %s "$build/sloppy-server")" "$(stripped_size "$build/sloppy-server")"
    printf 'c\t%s\t%s\t%s\t%s\tdynamically linked to libc\n' "$c_cold" "$c_warm" "$(stat -c %s "$build/c-server")" "$(stripped_size "$build/c-server")"
    printf 'bun\t%s\t-\t%s\t-\tbun build --compile, which contains the runtime; measured as bun bun/server.ts\n' "$bun_build" "$(stat -c %s "$build/bun-server")"
    printf 'node\t0\t-\t%s\t-\tno build step; the size is the node executable\n' "$(stat -Lc %s "$(command -v node)")"
} >"$info"
if command -v go >/dev/null; then
    rm -rf "$GOCACHE"
    go_cold=$(cd go && timed go build -trimpath -ldflags="-s -w" -o "$build/go-server" .)
    go_warm=$(cd "$changed/go" && timed go build -trimpath -ldflags="-s -w" -o "$build/go-changed" .)
    printf 'go\t%s\t%s\t%s\t%s\tstatic, already stripped by -s -w; the clean build compiles the standard library\n' "$go_cold" "$go_warm" "$(stat -c %s "$build/go-server")" "$(stripped_size "$build/go-server")" >>"$info"
fi
if command -v cargo >/dev/null; then
    rm -rf "$CARGO_TARGET_DIR"
    rust_cold=$(timed cargo build --release --offline --manifest-path rust/Cargo.toml)
    cp "$CARGO_TARGET_DIR/release/server" "$build/rust-server"
    # Cargo takes the copy for the same package, and goes by its time, which is before the clean build.
    touch "$changed/rust/src/main.rs"
    rust_warm=$(timed cargo build --release --offline --manifest-path "$changed/rust/Cargo.toml")
    printf 'rust\t%s\t%s\t%s\t%s\tcargo --release, dynamically linked to libc; std is precompiled\n' "$rust_cold" "$rust_warm" "$(stat -c %s "$build/rust-server")" "$(stripped_size "$build/rust-server")" >>"$info"
fi
if [ -n "$zig" ]; then
    rm -rf "$ZIG_GLOBAL_CACHE_DIR" "$ZIG_LOCAL_CACHE_DIR"
    zig_cold=$(timed "$zig" build-exe zig/server.zig -OReleaseFast -femit-bin="$build/zig-server")
    zig_warm=$(timed "$zig" build-exe "$changed/zig/server.zig" -OReleaseFast -femit-bin="$build/zig-changed")
    printf 'zig\t%s\t%s\t%s\t%s\t0.15.2, -OReleaseFast, static with no libc\n' "$zig_cold" "$zig_warm" "$(stat -c %s "$build/zig-server")" "$(stripped_size "$build/zig-server")" >>"$info"
fi

ONE_CORE=$(available_only $ONE_CORE)
FOUR_CORES=$(available_only $FOUR_CORES)
TWO_CORES=$(available_only $TWO_CORES)
ONE_CCD=$(available_only $ONE_CCD)

# The same request for everyone, and it has to get the same answer.
work_request=$(cat work-body.txt)
work_request="$work_request"$'\n'
WORK_ANSWER='{"lines":32,"total":'
work_answers=$build/work-answers

echo "== startup"
printf 'server\trun\tstartup_ms\n' >"$RESULTS/startup.tsv"
for server in $ONE_CORE; do
    check_port_free "$(port_of "$server")"
    for run in 1 2 3 4 5 6 7 8 9 10; do
        # shellcheck disable=SC2046
        ms=$("$build/loadgen" --startup -p "$(port_of "$server")" -u /plaintext -- taskset -c 16 prlimit --as=$AS_LIMIT $(command_of "$server"))
        printf '%s\t%s\t%s\n' "$server" "$run" "$ms" >>"$RESULTS/startup.tsv"
    done
done

printf 'server\tcores\troute\tconnections\trun\trps\tp50_us\tp90_us\tp99_us\tp999_us\tmax_us\terrors\tnon_ok\trss_kb\tuser_ms\tsys_ms\tcore_idle_pct\tload_avg\tload_idle_pct\n' >"$results"

# Idle and total jiffies, added up over a range of cores such as 16-19.
core_jiffies() {
    awk -v from="${1%%-*}" -v to="${1##*-}" '$1 ~ /^cpu[0-9]/ {n = substr($1, 4) + 0; if (n >= from && n <= to) {idle += $5 + $6; for (i = 2; i <= 9; i++) total += $i}} END {print idle, total}' /proc/stat
}

# User and system jiffies of these processes, which includes threads that have exited.
cpu_jiffies() {
    local pid
    for pid in "$@"; do
        cat "/proc/$pid/stat" 2>/dev/null
    done | awk '{sub(/^.*\) /, ""); user += $12; sys += $13} END {print user + 0, sys + 0}'
}

# The peak of each added up, so it counts memory the processes share more than once.
peak_rss() {
    local pid
    for pid in "$@"; do
        awk '/VmHWM/ {print $2}' "/proc/$pid/status" 2>/dev/null
    done | awk '{total += $1} END {print total + 0}'
}

# Stops if the servers aren't all doing the same work. The load generator only looks at the status.
check_work_answer() {
    local answer= expected line length=0
    exec 3<>"/dev/tcp/127.0.0.1/$2" || return
    printf 'POST /work HTTP/1.1\r\nHost: x\r\nContent-Length: %d\r\n\r\n%s' "${#work_request}" "$work_request" >&3
    # Not to the end, since some keep the connection open however it's asked.
    while IFS= read -r -t 5 line <&3; do
        line=${line%$'\r'}
        [ -n "$line" ] || break
        case ${line,,} in content-length:*) length=${line#*:} ;; esac
    done
    IFS= read -r -N "$((length))" -t 5 answer <&3
    exec 3<&- 3>&-
    [ -s "$work_answers" ] || printf '%s\n' "$answer" >"$work_answers"
    expected=$(cat "$work_answers")
    if [ "$answer" != "$expected" ] || [[ $answer != "$WORK_ANSWER"* ]]; then
        echo "$1 gives a different answer to /work: $answer, against $expected" >&2
        exit 1
    fi
}

measure() {
    local server=$1 server_cores=$2 load_cores=$3 threads=$4 route=$5 connections=$6 run=$7
    local port args line cpu_a cpu_b server_a server_b load_a load_b rss idle load_idle all copy
    port=$(port_of "$server")
    case $route in
    plaintext) args=(-u /plaintext) ;;
    json) args=(-u /json) ;;
    param) args=(-u /users/42) ;;
    echo) args=(-m POST -u /echo -b "$(printf 'x%.0s' {1..512})") ;;
    work) args=(-m POST -u /work -b "$work_request") ;;
    esac
    check_memory
    check_port_free "$port"
    local reuse=()
    case $server in
    c-mp | bun-mp | sloppy-mp) reuse=(REUSEPORT=1) ;;
    esac
    for copy in $(seq 1 "$(copies_of "$server" "$server_cores")"); do
        # shellcheck disable=SC2046
        env "${reuse[@]}" taskset -c "$server_cores" prlimit --as=$AS_LIMIT $(command_of "$server") >"$build/$server.log" 2>&1 &
        started_pids="$started_pids $!"
    done
    for _ in $(seq 1 100); do
        (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null && break
        sleep 0.05
    done
    # Every copy and worker has to have the port before the connections are made, or the first would get them all.
    case $server in
    *-mp) sleep 1 ;;
    esac
    [ "$route" = work ] && check_work_answer "$server" "$port"
    # shellcheck disable=SC2086
    all=$(descendants $started_pids)
    # shellcheck disable=SC2086
    read -r -a cpu_a < <(cpu_jiffies $all)
    read -r -a server_a < <(core_jiffies "$server_cores")
    read -r -a load_a < <(core_jiffies "$load_cores")
    line=$(taskset -c "$load_cores" "$build/loadgen" -p "$port" -c "$connections" -t "$threads" -d "$SECS" -w "$WARMUP" "${args[@]}")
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
    printf '%s\t%s\t%s\t%s\t%s\t' "$server" "$server_cores" "$route" "$connections" "$run" >>"$results"
    echo "$line" | awk '{for (i = 1; i <= NF; i++) {split($i, kv, "="); printf "%s\t", kv[2]}}' >>"$results"
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$rss" "$(((cpu_b[0] - cpu_a[0]) * 10))" "$(((cpu_b[1] - cpu_a[1]) * 10))" "$idle" "$(cut -d' ' -f1 /proc/loadavg)" "$load_idle" >>"$results"
    echo "$server cores=$server_cores $route c=$connections run=$run: $line rss=${rss}kB idle=$idle% load_idle=$load_idle%"
}

: >"$work_answers"
echo "== one core"
for run in $(seq 1 "$RUNS"); do
    for server in $ONE_CORE; do
        for route in $ROUTES; do
            for connections in $CONNECTIONS; do
                measure "$server" 16 18-21 4 "$route" "$connections" "$run"
            done
        done
    done
done

# With more than one core. Go, Rust and Zig use all of them as they stand, and the -mp servers are one process per core.
echo "== four cores"
for run in $(seq 1 "$RUNS"); do
    for server in $FOUR_CORES; do
        for route in plaintext work; do
            measure "$server" 16-19 20-23 4 "$route" 64 "$run"
        done
    done
done

# Six cores of load on two of server, which is a check on the four-core table: there the load generator can run out first, and two of the server's cores
# share an L3 with it. Here the load generator has room, and every packet crosses between the CCDs, as in the one-core table.
echo "== two cores"
for run in $(seq 1 "$RUNS"); do
    for server in $TWO_CORES; do
        for route in plaintext work; do
            measure "$server" 16-17 18-23 6 "$route" 64 "$run"
        done
    done
done

# Four cores again, but all of the server's on one CCD, where 16-19 is split across two. Go in particular gives very different numbers on the two.
echo "== four cores on one CCD"
for run in $(seq 1 "$RUNS"); do
    for server in $ONE_CCD; do
        for route in plaintext work; do
            measure "$server" 20-23 16-19 4 "$route" 64 "$run"
        done
    done
done

stop_server
./report.sh >"$RESULTS/tables.md"
echo "done: $RESULTS/tables.md"
