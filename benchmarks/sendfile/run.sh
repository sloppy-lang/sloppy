#!/usr/bin/env bash
# Sending files: a 1 MB and a 100 MB file served by `.static` to a local client, and a 100 MB `fetch.fromFile` upload to a local server.
#   BUILD=dir ./run.sh [ROUNDS]
#   BENCH_ONLY=1, STANDALONE_ONLY=1, SERVE_ONLY=1 (no upload) and SIZES="16kb 1mb" run less of it. TLS=1 serves over TLS, with serve_tls.slop, and uploads
#   nothing. Whether the kernel took the keys, which needs Linux's `tls` module loaded, is said first.
# First `sloppy test --bench` on bench.slop, for the time a run takes and the counters, which see only the Sloppy side and only its own code, not the
# kernel's. Then each side on its own as a process, for the rate and its CPU time, user and system, over all of it. The server is on core 16 and peer.c
# on 18, or SERVER_CPU and PEER_CPU, so the two don't share one. The load average goes beside each, as the numbers depend on what else the machine is doing.
set -u -o pipefail
guard_seconds=1800
. "$(dirname "$0")/../../compiler/tests/guard.sh"
here=$(cd "$(dirname "$0")" && pwd)
sloppy=${SLOPPY:-$here/../../compiler/build/sloppy}
build=${BUILD:-$here/build}
rounds=${1:-3}
server_cpu=${SERVER_CPU:-16} peer_cpu=${PEER_CPU:-18}
mkdir -p "$build/files"
ulimit -c 0
pids=()
trap 'for p in "${pids[@]}"; do kill -KILL "$p" 2>/dev/null; done' EXIT

clang -O2 -o "$build/peer" "$here/peer.c" -lpthread -lssl -lcrypto || exit 1
clang -O2 -o "$build/rusage" "$here/../io/rusage.c" || exit 1
"$sloppy" build --release -o "$build/serve" "$here/serve.slop" || exit 1
"$sloppy" build --release -o "$build/serve_tls" "$here/serve_tls.slop" || exit 1
"$sloppy" build --release -o "$build/upload" "$here/upload.slop" || exit 1
printf x >"$build/files/tiny"
[ -f "$build/files/16kb" ] || head -c 16384 /dev/urandom >"$build/files/16kb"
[ -f "$build/files/128kb" ] || head -c 131072 /dev/urandom >"$build/files/128kb"
[ -f "$build/files/1mb" ] || head -c 1048576 /dev/urandom >"$build/files/1mb"
[ -f "$build/files/100mb" ] || head -c 104857600 /dev/urandom >"$build/files/100mb"
cat "$build/files/"* >/dev/null # in the page cache, as a served file usually is

wait_for() { # a port
    for _ in $(seq 1 200); do
        (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null && return 0
        sleep 0.05
    done
    echo "nothing came up on $1" >&2
    exit 1
}

control=18731 sink=18732 served=18733
taskset -c "$peer_cpu" "$build/peer" serve $control $sink >/dev/null &
pids+=($!)
wait_for $control
wait_for $sink

load() { cut -d' ' -f1-3 /proc/loadavg; }

if [ "${STANDALONE_ONLY:-}" != 1 ]; then
    echo "== sloppy test --bench, load average $(load), $(nproc) cores"
    SENDFILE_DIR=$build/files SENDFILE_CONTROL=$control SENDFILE_SINK=$sink XDG_CACHE_HOME=$build/xdg taskset -c "$server_cpu" \
        timeout -k 5 600 "$sloppy" test --bench "$here/bench.slop"
    echo "   load average after: $(load)"
fi
[ "${BENCH_ONLY:-}" = 1 ] && exit 0

serve=("$build/serve" "$build/files")
get=get
label=serve
if [ "${TLS:-}" = 1 ]; then
    label="serve over TLS"
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout "$build/key.pem" -out "$build/cert.pem" -days 2 -subj /CN=localhost 2>/dev/null || exit 1
    serve=("$build/serve_tls" "$build/files")
    get=gettls
    SERVE_ONLY=1
    if [ -r /proc/net/tls_stat ]; then echo "== over TLS, with the kernel's tls module: $(tr -s ' \n' ' ' </proc/net/tls_stat)"; else echo "== over TLS, without the kernel's tls module, so OpenSSL encrypts"; fi
fi

echo "== each side on its own"
printf 'what\tround\tmb_per_s\tuser_ms_per_gb\tsystem_ms_per_gb\tcpu_us_per_request\tload_1m\n'
for round in $(seq 1 "$rounds"); do
    for size in ${SIZES:-16kb 128kb 1mb 100mb}; do
        case $size in 16kb) count=40000 ;; 128kb) count=10000 ;; 1mb) count=2000 ;; *) count=30 ;; esac
        if [ "$get" = gettls ]; then
            taskset -c "$server_cpu" "$build/rusage" "${serve[@]}" $served "$build/cert.pem" "$build/key.pem" 2>"$build/serve.rusage" &
        else
            taskset -c "$server_cpu" "$build/rusage" "${serve[@]}" $served 2>"$build/serve.rusage" &
        fi
        server=$!
        pids+=($server)
        wait_for $served
        line=$(taskset -c "$peer_cpu" "$build/peer" $get $served /$size $count 2>/dev/null)
        kill -TERM "$(pgrep -P $server)" 2>/dev/null
        wait $server
        bytes=$(echo "$line" | sed 's/.*bytes=\([0-9]*\).*/\1/')
        rate=$(echo "$line" | sed 's/.*mb_per_s=\([0-9.]*\).*/\1/')
        read -r user system < <(sed 's/user_s=\([0-9.]*\) system_s=\([0-9.]*\).*/\1 \2/' "$build/serve.rusage")
        awk -v what="$label $size" -v round="$round" -v rate="$rate" -v bytes="$bytes" -v u="$user" -v s="$system" -v n="$count" -v avg="$(cut -d' ' -f1 /proc/loadavg)" \
            'BEGIN { printf "%s\t%s\t%s\t%.1f\t%.1f\t%.1f\t%s\n", what, round, rate, u * 1e3 / (bytes / 1e9), s * 1e3 / (bytes / 1e9), (u + s) * 1e6 / n, avg }'
    done
    [ "${SERVE_ONLY:-}" = 1 ] && continue
    taskset -c "$server_cpu" "$build/rusage" "$build/upload" "http://127.0.0.1:$sink/" "$build/files/100mb" 30 >"$build/upload.out" 2>"$build/upload.rusage"
    bytes=$(sed 's/.*bytes=\([0-9]*\).*/\1/' "$build/upload.out")
    rate=$(sed 's/.*mb_per_s=\([0-9.]*\).*/\1/' "$build/upload.out")
    read -r user system < <(sed 's/user_s=\([0-9.]*\) system_s=\([0-9.]*\).*/\1 \2/' "$build/upload.rusage")
    awk -v round="$round" -v rate="$rate" -v bytes="$bytes" -v u="$user" -v s="$system" -v avg="$(cut -d' ' -f1 /proc/loadavg)" \
        'BEGIN { printf "upload 100mb\t%s\t%.1f\t%.1f\t%.1f\t%.1f\t%s\n", round, rate, u * 1e3 / (bytes / 1e9), s * 1e3 / (bytes / 1e9), (u + s) * 1e6 / 30, avg }'
done
