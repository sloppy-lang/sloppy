#!/usr/bin/env bash
# One server against another under benchmarks/http's load, taking turns round by round, with where the core's time went and the load average beside each rate.
#   BUILD=dir ./http.sh ROUNDS CONNECTIONS ROUTE name=port=command...      a command's leading VAR=value words are its environment
#   BUILD=/tmp/b ./http.sh 5 64 /plaintext c=18086=/tmp/b/c-server uring=18081="SLOPPY_IO=uring /tmp/b/sloppy-server"
# The server is on core 16 and the load on 18-21, as in ../http. User and system are the server's own, softirq is the core's, in µs a request.
set -u -o pipefail
guard_seconds=3600
. "$(dirname "$0")/../../compiler/tests/guard.sh"
build=${BUILD:?where loadgen is}
rounds=$1
connections=$2
route=$3
shift 3
secs=${SECS:-4}
ulimit -c 0
pid=
trap '[ -n "$pid" ] && kill -KILL "$pid" 2>/dev/null' EXIT

core() { awk '$1 == "cpu16" {print $2 + $3, $4, $5 + $6, $8, $2 + $3 + $4 + $5 + $6 + $7 + $8 + $9}' /proc/stat; }
own() { awk '{print $14, $15}' "/proc/$1/stat"; }

args=(-u "$route")
if [ "$route" = /work ]; then args=(-m POST -u /work -b "$(cat "$(dirname "$0")/../http/work-body.txt")"$'\n'); fi
printf 'server\tconnections\tround\trps\tp50_us\tp99_us\terrors\tuser_us\tsystem_us\tsoftirq_us\tcore_idle_pct\tload_1m\n'
for round in $(seq 1 "$rounds"); do
    for spec in "$@"; do
        name=${spec%%=*}
        rest=${spec#*=}
        port=${rest%%=*}
        command=${rest#*=}
        [ -z "$(ss -ltnH "sport = :$port")" ] || { echo "port $port is in use" >&2; exit 1; }
        # shellcheck disable=SC2086
        env $command >/dev/null 2>&1 &
        pid=$!
        taskset -pc 16 "$pid" >/dev/null
        for _ in $(seq 1 200); do
            (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null && break
            sleep 0.05
        done
        taskset -c 18-21 "$build/loadgen" -p "$port" -c "$connections" -t 4 -d 1 -w 0 "${args[@]}" >/dev/null
        read -r -a c0 < <(core)
        read -r -a o0 < <(own "$pid")
        line=$(taskset -c 18-21 "$build/loadgen" -p "$port" -c "$connections" -t 4 -d "$secs" -w 0 "${args[@]}")
        read -r -a c1 < <(core)
        read -r -a o1 < <(own "$pid")
        kill -KILL "$pid" 2>/dev/null
        wait "$pid" 2>/dev/null
        pid=
        rps=$(echo "$line" | sed 's/^rps=\([0-9]*\).*/\1/')
        awk -v name="$name" -v conns="$connections" -v round="$round" -v rps="$rps" -v line="$line" -v secs="$secs" \
            -v u="$((o1[0] - o0[0]))" -v s="$((o1[1] - o0[1]))" -v soft="$((c1[3] - c0[3]))" -v idle="$((c1[2] - c0[2]))" -v total="$((c1[4] - c0[4]))" -v avg="$(cut -d' ' -f1 /proc/loadavg)" 'BEGIN {
            split(line, f, " "); sub(/.*=/, "", f[2]); sub(/.*=/, "", f[4]); sub(/.*=/, "", f[7])
            requests = rps * secs
            printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%.2f\t%.2f\t%.2f\t%.0f\t%s\n", name, conns, round, rps, f[2], f[4], f[7], u * 1e4 / requests, s * 1e4 / requests, soft * 1e4 / requests, idle * 100 / (total + 1), avg
        }'
    done
done
