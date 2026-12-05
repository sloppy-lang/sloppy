#!/usr/bin/env bash
# What `Decimal` costs, against sloppy-dev's plans/decimal-plan.md section 9's targets: ops.slop and sql.slop built with --release, each run RUNS times pinned to one
# core while holding the suite lock, so another job's tests don't run beside it. Java's BigDecimal and Python's decimal go beside them where they're
# installed; nothing is fetched.
#   ./run.sh                 RUNS=3 runs of ROUNDS=5 rounds each, on CPU=7
#   PG=1 ./run.sh            pg.slop too, on a throwaway PostgreSQL in Docker
#   ALLOCATIONS=1 ./run.sh   objects made per item too, by running a -g build of ops.slop under gdb once
#   BUILD=dir, SLOPPY=path   where the binaries go, and which compiler builds them
# Each line is the fastest run's time per item in ns, with the slowest run's beside it as the spread. The load average is said before and after.
# It isn't part of test.sh: a benchmark on a busy machine is a flake there.
set -u -o pipefail
guard_seconds=3600
. "$(dirname "$0")/../../compiler/tests/guard.sh"
here=$(cd "$(dirname "$0")" && pwd)
sloppy=${SLOPPY:-$here/../../compiler/build/sloppy}
build=${BUILD:-$here/build}
runs=${RUNS:-3} rounds=${ROUNDS:-5} cpu=${CPU:-7}
mkdir -p "$build"
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$build/xdg}
raw=$build/raw
rm -rf "$raw"
mkdir -p "$raw"

"$sloppy" build --release -o "$build/ops" "$here/ops.slop" || exit 1
"$sloppy" build --release -o "$build/sql" "$here/sql.slop" || exit 1
[ "${PG:-}" = 1 ] && { "$sloppy" build --release -o "$build/pg" "$here/pg.slop" || exit 1; }
[ "${ALLOCATIONS:-}" = 1 ] && { "$sloppy" build --release -g -o "$build/ops-g" "$here/ops.slop" || exit 1; }

load() { cut -d' ' -f1-3 /proc/loadavg; }
exec 9>/tmp/sloppy-suite.lock
flock 9
echo "load average $(load), $(nproc) cores, on core $cpu, $runs runs of $rounds rounds"
for run in $(seq 1 "$runs"); do
    taskset -c "$cpu" "$build/ops" "$rounds" >>"$raw/sloppy" 2>/dev/null || exit 1
    taskset -c "$cpu" "$build/sql" "$rounds" >>"$raw/sloppy" || exit 1
    if [ "${PG:-}" = 1 ]; then taskset -c "$cpu" "$build/pg" "$rounds" >>"$raw/sloppy" || exit 1; fi
    if command -v java >/dev/null; then taskset -c "$cpu" java "$here/DecimalBench.java" "$rounds" >>"$raw/java" || exit 1; fi
done
if command -v python3 >/dev/null; then taskset -c "$cpu" python3 -I "$here/decimal_bench.py" "$rounds" >>"$raw/python" || exit 1; fi
echo "load average after: $(load)"
flock -u 9

if [ "${ALLOCATIONS:-}" = 1 ]; then
    # The count is the first variable in the runtime's TLS: its offset there, below the thread pointer, at the top of the block.
    tls=$(readelf -lW "$build/ops-g" | awk '$1 == "TLS" { print $6, $8 }')
    at=$(nm "$build/ops-g" | awk '/ sl_alloc_count/ { print $1 }')
    read -r size align <<<"$tls"
    count_at=$(( ((size + align - 1) / align * align) - 0x$at ))
    gdb -q -batch -ex "set \$count_at = $count_at" -x "$here/allocations.gdb" --args "$build/ops-g" 1 >"$raw/gdb" 2>/dev/null
    # The program's own lines come at the end, as its stdout isn't a terminal, so the nth count goes with the nth line.
    awk -F'\t' '$1 == "from" { from = $2 } $1 == "to" { made[++m] = $2 - from } NF == 3 { name[++n] = $1; items[n] = $3 }
        END { for (i = 1; i <= n; i++) printf "%s\t%.2f\n", name[i], made[i] / items[i] }' "$raw/gdb" >"$raw/objects"
fi

[ -f "$raw/java" ] || : >"$raw/java"
[ -f "$raw/python" ] || : >"$raw/python"
[ -f "$raw/objects" ] || : >"$raw/objects"
printf '%-44s %9s %9s %9s %9s %8s\n' "ns per item" Sloppy slowest Java Python objects
awk -F'\t' '
    FILENAME ~ /\/sloppy$/ { if (!($1 in low)) { order[++n] = $1; low[$1] = $2; high[$1] = $2 } if ($2 < low[$1]) low[$1] = $2; if ($2 > high[$1]) high[$1] = $2; next }
    FILENAME ~ /\/java$/ { if (!($1 in java) || $2 < java[$1]) java[$1] = $2; next }
    FILENAME ~ /\/python$/ { python[$1] = $2; next }
    { objects[$1] = $2 }
    END {
        for (i = 1; i <= n; i++) {
            k = order[i]
            printf "%-44s %9.2f %9.2f %9s %9s %8s\n", k, low[k], high[k], k in java ? sprintf("%.2f", java[k]) : "", k in python ? sprintf("%.1f", python[k]) : "", k in objects ? objects[k] : ""
        }
    }' "$raw/sloppy" "$raw/java" "$raw/python" "$raw/objects"
