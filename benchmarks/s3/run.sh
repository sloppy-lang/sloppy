#!/usr/bin/env bash
# The S3 client's throughput, on loopback, against a sink that hashes nothing (sink.c) and against MinIO, with curl and a C client beside it for scale.
#   ./run.sh [ROUNDS]
#   SECTIONS="primitives sink keep curl minio counts profile" picks what runs, all of it by default. BUILD=dir is where everything goes (compiler/build/s3bench),
#   and BIG=path is the 1 GiB file for `putFile` (made in BUILD if it isn't there).
# The client runs on CLIENT_CPU (4), with that core's other thread (16) left alone, unless a line says "unpinned". The sink and MinIO get SERVER_CPUS
# (0-3,12-15), the same CCD, which MinIO is held to with --cpus 6 and 6 GB, its data on a tmpfs inside that. Each line is one run: MiB/s; the client's own
# CPU time, user and system, in seconds per GiB moved; how long its core was busy per GiB, which adds the interrupts and softirqs the kernel doesn't charge to
# any process (on loopback, much of the receiving side's TCP work runs there); the server's CPU per GiB; the load average; and how many requests went on a
# connection kept from before, how many opened one, and over which protocol. The summary after each section has the median of the rounds and their range.
set -u -o pipefail
guard_seconds=3000
. "$(dirname "$0")/../../compiler/tests/guard.sh"
here=$(cd "$(dirname "$0")" && pwd)
sloppy=${SLOPPY:-$here/../../compiler/build/sloppy}
build=${BUILD:-$here/../../compiler/build/s3bench}
rounds=${1:-3}
sections=" ${SECTIONS:-primitives sink keep curl minio counts profile} "
client_cpu=${CLIENT_CPU:-4}
server_cpus=${SERVER_CPUS:-0-3,12-15}
image=cgr.dev/chainguard/minio:latest
key=benchkey secret=bench-secret-not-real
plain_port=61811 tls_port=61812 # above the ephemeral range, 32768-60999, so no client socket holds one
mkdir -p "$build"
export XDG_CACHE_HOME=$build/xdg
unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_REGION AWS_DEFAULT_REGION AWS_PROFILE AWS_CONFIG_FILE AWS_SHARED_CREDENTIALS_FILE AWS_ENDPOINT_URL AWS_ENDPOINT_URL_S3
ulimit -c 0
pids=()
containers=()
cleanup() {
    for p in "${pids[@]}"; do kill -KILL "$p" 2>/dev/null; done
    for c in "${containers[@]}"; do docker stop -t 2 "$c" >/dev/null 2>&1; done
}
trap cleanup EXIT

clang -O2 -o "$build/sink" "$here/sink.c" -lpthread -lssl -lcrypto || exit 1
clang -O2 -o "$build/rusage" "$here/../io/rusage.c" || exit 1
clang -O2 -shared -fPIC -o "$build/count.so" "$here/count.c" -ldl || exit 1
clang -O2 -shared -fPIC -o "$build/prof.so" "$here/prof.c" -ldl || exit 1
clang -O2 -shared -fPIC -o "$build/notrim.so" "$here/notrim.c" || exit 1
"$sloppy" build --release -o "$build/bench" "$here/bench.slop" || exit 1
big=${BIG:-$build/big}
[ -f "$big" ] || head -c 1073741824 /dev/urandom >"$big"
[ -f "$build/body8m" ] || head -c 8388608 /dev/urandom >"$build/body8m"
cat "$big" "$build/body8m" >/dev/null # in the page cache, as a file just written is
if [ ! -f "$build/certs/public.crt" ]; then
    mkdir -p "$build/certs"
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout "$build/certs/private.key" -out "$build/certs/public.crt" -days 30 \
        -subj /CN=localhost -addext "subjectAltName=IP:127.0.0.1,DNS:localhost" 2>/dev/null || exit 1
    chmod 644 "$build/certs/private.key" # MinIO reads it as another user; it's made here and guards nothing
fi
cert=$build/certs/public.crt

wait_for() { # a port
    for _ in $(seq 1 400); do
        (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null && return 0
        sleep 0.05
    done
    echo "nothing came up on $1" >&2
    exit 1
}
load() { cut -d' ' -f1 /proc/loadavg; }
rows=$build/rows.tsv
touch "$rows"
header() { printf 'what\tround\tmib_per_s\tuser_s_per_gib\tsystem_s_per_gib\tcpu_s_per_gib\tcore_s_per_gib\tserver_cpu_s_per_gib\tload_1m\tconnections\n'; }
row() { # what, round, bytes, seconds, user, system, the client core's busy seconds or -, the server's CPU seconds, what the client said of its connections
    awk -v what="$1" -v round="$2" -v bytes="$3" -v s="$4" -v u="$5" -v sy="$6" -v core="$7" -v server="$8" -v avg="$(load)" -v conns="${9:--}" \
        'BEGIN { g = bytes / 1073741824; printf "%s\t%s\t%.1f\t%.3f\t%.3f\t%.3f\t%s\t%.3f\t%s\t%s\n", what, round, bytes / 1048576 / s, u / g, sy / g, (u + sy) / g,
                 core == "-" ? "-" : sprintf("%.3f", core / g), server / g, avg, conns }' | tee -a "$rows"
}
# How long the client's core has been busy, in seconds: user, system, and the interrupts and softirqs that the kernel counts apart from any process, which on
# loopback is much of the receiving side's TCP work.
core_busy() { awk -v cpu="cpu$client_cpu" '$1 == cpu { printf "%.2f\n", ($2 + $3 + $4 + $7 + $8) / 100 }' /proc/stat; }
# The CPU seconds the servers have used so far: the sinks' from /proc, at 10 ms a tick, which keeps what exited threads used, and MinIO's from its cgroup.
server_pids=()
server_groups=()
fresh="" # what to run before each run that writes, to start on an empty store
server_cpu() {
    local total=0 p g
    for p in "${server_pids[@]}"; do total=$(awk -v t="$total" '{ print t + ($14 + $15) / 100 }' "/proc/$p/stat"); done
    for g in "${server_groups[@]}"; do total=$(awk -v t="$total" '$1 == "usage_usec" { print t + $2 / 1e6 }' "$g/cpu.stat"); done
    echo "$total"
}
summary() { # the rows since `mark`, as median [low-high] per line
    echo "-- median of $rounds [low-high]: MiB/s; the client's CPU s/GiB; its core's busy s/GiB; the server's CPU s/GiB"
    tail -n +"$1" "$rows" | awk -F'\t' '
        { if (!($1 in n)) order[++k] = $1; n[$1]++; r[$1, n[$1]] = $3; c[$1, n[$1]] = $6; b[$1, n[$1]] = $7; s[$1, n[$1]] = $8 }
        function med(a, key, m,   i, v) { for (i = 1; i <= m; i++) v[i] = a[key, i]; asort(v); return m % 2 ? v[(m + 1) / 2] : (v[m / 2] + v[m / 2 + 1]) / 2 }
        function lo(a, key, m,   i, v) { for (i = 1; i <= m; i++) v[i] = a[key, i]; asort(v); return v[1] }
        function hi(a, key, m,   i, v) { for (i = 1; i <= m; i++) v[i] = a[key, i]; asort(v); return v[m] }
        END { for (i = 1; i <= k; i++) { w = order[i]; m = n[w]; core = b[w, 1] == "-" ? "     -" : sprintf("%6.3f", med(b, w, m))
              printf "%-46s %8.1f [%.1f-%.1f]   %6.3f [%.3f-%.3f]   %s   %6.3f\n", w, med(r, w, m), lo(r, w, m), hi(r, w, m), med(c, w, m), lo(c, w, m), hi(c, w, m), core, med(s, w, m) } }'
}
mark() { echo $(($(wc -l <"$rows") + 1)); }

# bench LABEL CPUS ARGS...: rounds of build/bench, under rusage, pinned to CPUS unless it's empty.
bench() {
    local label=$1 cpus=$2
    shift 2
    local pin=()
    [ -n "$cpus" ] && pin=(taskset -c "$cpus")
    for round in $(seq 1 "$rounds"); do
        local before after
        if [ -n "$fresh" ] && [ "$1" != get ] && [ "$1" != stream ]; then
            if [[ $2 == https* ]]; then $fresh tls; else $fresh plain; fi
        fi
        local core_before core_after core=-
        before=$(server_cpu)
        core_before=$(core_busy)
        if ! nice -n 19 "${pin[@]}" "$build/rusage" "$build/bench" "$@" >"$build/out" 2>"$build/rusage.out"; then
            echo "$label: failed: $(tail -c 400 "$build/out") $(tail -c 400 "$build/rusage.out")"
            continue
        fi
        core_after=$(core_busy)
        after=$(server_cpu)
        [ -n "$cpus" ] && core=$(awk -v a="$core_before" -v b="$core_after" 'BEGIN { print b - a }')
        local bytes seconds user system
        bytes=$(sed 's/.*bytes=\([0-9]*\).*/\1/' "$build/out")
        seconds=$(sed 's/.*seconds=\([0-9.e-]*\).*/\1/' "$build/out")
        read -r user system < <(tail -1 "$build/rusage.out" | sed 's/user_s=\([0-9.]*\) system_s=\([0-9.]*\).*/\1 \2/')
        row "$label" "$round" "$bytes" "$seconds" "$user" "$system" "$core" "$(awk -v a="$before" -v b="$after" 'BEGIN { print b - a }')" "$(sed 's/.*\(reused=.*\)/\1/' "$build/out")"
    done
}

# timed LABEL BYTES COMMAND...: rounds of any command, timed from outside, under rusage on the client's core.
timed() {
    local label=$1 bytes=$2
    shift 2
    for round in $(seq 1 "$rounds"); do
        local began ended before after
        if [ -n "$fresh" ]; then
            if [[ $label == *https* ]]; then $fresh tls; else $fresh plain; fi
        fi
        local core_before core_after
        before=$(server_cpu)
        core_before=$(core_busy)
        began=$(date +%s%N)
        if ! nice -n 19 taskset -c "$client_cpu" "$build/rusage" "$@" >"$build/out" 2>"$build/rusage.out"; then
            echo "$label: failed: $(tail -c 400 "$build/out") $(tail -c 400 "$build/rusage.out")"
            continue
        fi
        ended=$(date +%s%N)
        core_after=$(core_busy)
        after=$(server_cpu)
        local user system
        read -r user system < <(tail -1 "$build/rusage.out" | sed 's/user_s=\([0-9.]*\) system_s=\([0-9.]*\).*/\1 \2/')
        row "$label" "$round" "$bytes" "$(awk -v a="$began" -v b="$ended" 'BEGIN { print (b - a) / 1e9 }')" "$user" "$system" \
            "$(awk -v a="$core_before" -v b="$core_after" 'BEGIN { print b - a }')" "$(awk -v a="$before" -v b="$after" 'BEGIN { print b - a }')"
    done
}

start_sink() {
    taskset -c "$server_cpus" "$build/sink" serve $plain_port &
    pids+=($!)
    server_pids+=($!)
    taskset -c "$server_cpus" "$build/sink" serve $tls_port "$cert" "$build/certs/private.key" &
    pids+=($!)
    server_pids+=($!)
    wait_for $plain_port
    wait_for $tls_port
}

# The whole matrix against one store: ENDPOINT_PLAIN ENDPOINT_TLS NAME COUNT, COUNT being how many 8 MiB objects each run moves.
matrix() {
    local plain=$1 tls=$2 name=$3 n=$4
    local v=2 over="" c
    for c in 1 4 8; do
        bench "$name put http c$c" "$client_cpu" put "$plain" $n $c - "" 4 "$v"
        bench "$name put https$over c$c" "$client_cpu" put "$tls" $n $c "$cert" "" 4 "$v"
    done
    for c in 1 8; do
        bench "$name put http c$c unpinned" "" put "$plain" $n $c - "" 4 "$v"
        bench "$name put https$over c$c unpinned" "" put "$tls" $n $c "$cert" "" 4 "$v"
    done
    for c in 1 8; do
        bench "$name unsigned http c$c" "$client_cpu" unsigned "$plain" $n $c - "" 4 "$v"
        bench "$name unsigned https$over c$c" "$client_cpu" unsigned "$tls" $n $c "$cert" "" 4 "$v"
    done
    for c in 1 4; do
        bench "$name get http c$c" "$client_cpu" get "$plain" $n $c - "" 4 "$v"
        bench "$name get https$over c$c" "$client_cpu" get "$tls" $n $c "$cert" "" 4 "$v"
        bench "$name stream http c$c" "$client_cpu" stream "$plain" $n $c - "" 4 "$v"
        bench "$name stream https$over c$c" "$client_cpu" stream "$tls" $n $c "$cert" "" 4 "$v"
    done
    for p in 1 4 8; do
        bench "$name putFile 1GiB http parallel $p" "$client_cpu" putfile "$plain" 2 1 - "$big" $p "$v"
        bench "$name putFile 1GiB https$over parallel $p" "$client_cpu" putfile "$tls" 2 1 "$cert" "$big" $p "$v"
    done
    bench "$name putFile 1GiB http parallel 4 unpinned" "" putfile "$plain" 2 1 - "$big" 4 "$v"
    bench "$name putFile 1GiB https$over parallel 4 unpinned" "" putfile "$tls" 2 1 "$cert" "$big" 4 "$v"
}

echo "== $(date -u +%FT%TZ), $(nproc) cores, load average $(cut -d' ' -f1-3 /proc/loadavg), kernel tls: $([ -r /proc/net/tls_stat ] && echo loaded || echo not loaded)"
header

if [[ $sections == *" primitives "* ]]; then
    echo "== OpenSSL's own SHA-256 and AES-256-GCM on the client's core, for scale (openssl speed, 8 MiB and 16 KiB blocks)"
    nice -n 19 taskset -c "$client_cpu" openssl speed -elapsed -seconds 2 -bytes 8388608 -evp sha256 2>/dev/null | tail -2
    nice -n 19 taskset -c "$client_cpu" openssl speed -elapsed -seconds 2 -bytes 16384 -evp aes-256-gcm 2>/dev/null | tail -2
fi

if [[ $sections == *" sink "* ]]; then
    start_sink
    m=$(mark)
    echo "== the sink, and what it takes from a C client that only writes, 1 MiB to a call"
    timed "C client to sink, http c1" $((400 * 8388608)) "$build/sink" blast $plain_port 400 8388608
    timed "C client to sink, https c1" $((400 * 8388608)) "$build/sink" blast $tls_port 400 8388608 tls
    echo "== Sloppy's client to the sink"
    matrix "http://127.0.0.1:$plain_port" "https://127.0.0.1:$tls_port" sink 400
    summary "$m"
fi

# What keeping memory would be worth, without changing the library: notrim.so makes malloc_trim do nothing. The runtime trims whenever it's idle after 4 MiB
# has been freed, which waiting for each 8 MiB body is, so every `get` gives its pages back and faults 2048 new ones in, zeroed, for the next. GLIBC_TUNABLES
# alone, tried first, changed nothing, since malloc_trim ignores the trim threshold.
if [[ $sections == *" keep "* ]]; then
    [[ $sections == *" sink "* ]] || start_sink
    m=$(mark)
    echo "== the same, with malloc_trim made to do nothing (LD_PRELOAD=notrim.so)"
    for what in get stream unsigned; do
        LD_PRELOAD=$build/notrim.so bench "sink $what http c1, no trim" "$client_cpu" $what "http://127.0.0.1:$plain_port" 400 1 - "" 4
        LD_PRELOAD=$build/notrim.so bench "sink $what https c1, no trim" "$client_cpu" $what "https://127.0.0.1:$tls_port" 400 1 "$cert" "" 4
    done
    LD_PRELOAD=$build/notrim.so bench "sink get http c4, no trim" "$client_cpu" get "http://127.0.0.1:$plain_port" 400 4 - "" 4
    LD_PRELOAD=$build/notrim.so bench "sink putFile 1GiB https parallel 4, no trim" "$client_cpu" putfile "https://127.0.0.1:$tls_port" 2 1 "$cert" "$big" 4
    summary "$m"
fi

if [[ $sections == *" curl "* ]]; then
    [[ $sections == *" sink "* ]] || start_sink
    m=$(mark)
    echo "== curl uploading the same 8 MiB file 400 times on one connection (-T, URL globbing), plain and TLS, to the sink"
    timed "curl to sink, http c1" $((400 * 8388608)) curl -sS -o /dev/null -H "Expect:" -T "$build/body8m" "http://127.0.0.1:$plain_port/bench/obj-[1-400]"
    timed "curl to sink, https c1" $((400 * 8388608)) curl -sS -o /dev/null -H "Expect:" --cacert "$cert" -T "$build/body8m" "https://127.0.0.1:$tls_port/bench/obj-[1-400]"
    timed "curl from sink, http c1" $((400 * 8388608)) curl -sS -o /dev/null "http://127.0.0.1:$plain_port/bench/obj-[1-400]"
    timed "curl from sink, https c1" $((400 * 8388608)) curl -sS -o /dev/null --cacert "$cert" "https://127.0.0.1:$tls_port/bench/obj-[1-400]"
    summary "$m"
fi

pport=61821 tport=61822
minio_round=0
start_minio() { # NAME PORT CERTS: a directory with public.crt and private.key for TLS, or an empty one for plain HTTP
    docker run -d --rm --pull never --name "$1" --cpus 6 --cpuset-cpus "$server_cpus" --memory 6g --memory-swap 6g --tmpfs /data:size=3g,uid=65532,gid=65532 \
        -v "$3:/certs:ro" -e MINIO_ROOT_USER=$key -e MINIO_ROOT_PASSWORD=$secret -p "127.0.0.1:$2:9000" "$image" server /data --certs-dir /certs >/dev/null || exit 1
    containers+=("$1") # so the trap stops it whatever happens next
}
stop_minio() { docker stop -t 5 "$1" >/dev/null 2>&1; }
minio_up() { # PORT SCHEME
    for _ in $(seq 1 300); do
        [ "$(curl -s -o /dev/null -w '%{http_code}' -k "$2://127.0.0.1:$1/minio/health/ready")" = 200 ] && return 0
        sleep 0.1
    done
    echo "MinIO didn't come up on $1" >&2
    exit 1
}
# MinIO moves what's overwritten to a trash it empties now and then, which fills a tmpfs within a few runs, so each run that writes starts on new ones: one
# plain, and one with the certificate, as MinIO serves one or the other on its port. Each has the bucket, made by a run of nothing.
declare -A minio_of # plain and tls: the container running now
fresh_minio() { # plain, tls, or both if not given
    local which c
    for which in ${1:-plain tls}; do
        [ -n "${minio_of[$which]:-}" ] && stop_minio "${minio_of[$which]}"
        minio_round=$((minio_round + 1))
        if [ "$which" = plain ]; then
            start_minio "s3bench-minio-plain-$$-$minio_round" $pport "$build/nocerts"
            minio_up $pport http
            "$build/bench" put "http://127.0.0.1:$pport" 0 1 >/dev/null || exit 1
        else
            start_minio "s3bench-minio-tls-$$-$minio_round" $tport "$build/certs"
            minio_up $tport https
            "$build/bench" put "https://127.0.0.1:$tport" 0 1 "$cert" >/dev/null || exit 1
        fi
        minio_of[$which]=s3bench-minio-$which-$$-$minio_round
    done
    # Only what's running now: a stopped one's cgroup is gone.
    containers=()
    server_groups=()
    for c in "${minio_of[@]}"; do
        containers+=("$c")
        server_groups+=("/sys/fs/cgroup/system.slice/docker-$(docker inspect --format '{{.Id}}' "$c").scope")
    done
}

if [[ $sections == *" minio "* ]]; then
    m=$(mark)
    echo "== MinIO ($image, $(docker image inspect --format '{{.Id}}' $image | cut -c1-19)), --cpus 6 on $server_cpus, 6 GB, data on a 3 GB tmpfs"
    mkdir -p "$build/nocerts"
    fresh_minio
    fresh=fresh_minio
    # The objects `get` reads are the ones `put` leaves, so put runs first in each.
    matrix "http://127.0.0.1:$pport" "https://127.0.0.1:$tport" minio 200
    bench "minio put https h1 c1" "$client_cpu" put "https://127.0.0.1:$tport" 200 1 "$cert" "" 4 1
    bench "minio get https h1 c1" "$client_cpu" get "https://127.0.0.1:$tport" 200 1 "$cert" "" 4 1
    bench "minio putFile 1GiB https h1 parallel 4" "$client_cpu" putfile "https://127.0.0.1:$tport" 2 1 "$cert" "$big" 4 1
    timed "curl to minio, http c1 (sigv4, unsigned)" $((200 * 8388608)) curl -sS -o /dev/null -f -H "Expect:" --aws-sigv4 "aws:amz:us-east-1:s3" --user "$key:$secret" \
        -T "$build/body8m" "http://127.0.0.1:$pport/bench/curl-[1-200]"
    timed "curl to minio, https c1 (sigv4, unsigned)" $((200 * 8388608)) curl -sS -o /dev/null -f -H "Expect:" --http1.1 --aws-sigv4 "aws:amz:us-east-1:s3" --user "$key:$secret" \
        --cacert "$cert" -T "$build/body8m" "https://127.0.0.1:$tport/bench/curl-[1-200]"
    summary "$m"
    for c in "${containers[@]}"; do stop_minio "$c"; done
    containers=()
    server_groups=()
    minio_of=()
    fresh=""
fi

# What each request costs in calls and allocations, for one 8 MiB object or one 1 GiB file, by count.c, which only counts.
if [[ $sections == *" counts "* ]]; then
    [[ $sections == *" sink "* || $sections == *" curl "* ]] || start_sink
    echo "== calls, by count.c (LD_PRELOAD), against the sink: 20 requests of each, counts divided by nothing"
    for what in "put http" "put https" "unsigned http" "unsigned https" "get http" "get https" "stream http" "stream https"; do
        set -- $what
        if [ "$2" = http ]; then url=http://127.0.0.1:$plain_port ca=-; else url=https://127.0.0.1:$tls_port ca=$cert; fi
        COUNT_OUT=$build/counts.txt LD_PRELOAD=$build/count.so "$build/bench" "$1" "$url" 20 1 "$ca" >/dev/null || echo "$what failed"
        echo "-- $what, 20 x 8 MiB (and one bucket create)"
        cat "$build/counts.txt"
    done
    for what in "http" "https"; do
        if [ "$what" = http ]; then url=http://127.0.0.1:$plain_port ca=-; else url=https://127.0.0.1:$tls_port ca=$cert; fi
        COUNT_OUT=$build/counts.txt LD_PRELOAD=$build/count.so "$build/bench" putfile "$url" 1 1 "$ca" "$big" 4 >/dev/null || echo "putfile $what failed"
        echo "-- putFile $what, 1 x 1 GiB, parallel 4"
        cat "$build/counts.txt"
    done
fi

# Where the client's CPU time goes, by prof.c, a sample each millisecond of CPU (perf isn't on this machine), named by where.sh. The program is built again
# with -g, which is --release with its symbols kept, so they can be named.
if [[ $sections == *" profile "* ]]; then
    [[ $sections == *" sink "* || $sections == *" curl "* || $sections == *" counts "* ]] || start_sink
    "$sloppy" build --release -g -o "$build/bench-g" "$here/bench.slop" || exit 1
    for what in "put http" "put https" "unsigned http" "unsigned https" "get http" "get https" "stream http" "stream https" "putfile https"; do
        set -- $what
        if [ "$2" = http ]; then url=http://127.0.0.1:$plain_port ca=-; else url=https://127.0.0.1:$tls_port ca=$cert; fi
        n=400
        [ "$1" = putfile ] && n=3
        PROF_OUT=$build/samples.txt LD_PRELOAD=$build/prof.so taskset -c "$client_cpu" "$build/bench-g" "$1" "$url" $n 1 "$ca" "$big" 4 >"$build/out" || echo "$what failed"
        echo "-- profile: $what, $n x $([ "$1" = putfile ] && echo "1 GiB, parallel 4" || echo "8 MiB, c1"), $(wc -l <"$build/samples.txt") samples of 1 ms: $(sed 's/.*\(mib_per_s=[0-9.]*\).*/\1/' "$build/out")"
        "$here/where.sh" "$build/samples.txt" "$build/bench-g" 14
    done
fi
echo "== done, load average $(cut -d' ' -f1-3 /proc/loadavg)"
