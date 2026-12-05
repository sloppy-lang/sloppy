#!/usr/bin/env bash
# Inserting many rows: what a program's `values ${rows}` costs on PostgreSQL and SQLite, and the ways candidates_*.c time in C. Release builds, the median of
# RUNS runs after one that isn't counted, and the load average beside them. Against DATABASE_URL, which it writes to, or a PostgreSQL 17 of its own in docker.
#   ./run.sh                 everything about inserting
#   ./run.sh program         only the Sloppy programs
#   ./run.sh formats         reading 100,000 rows of each common type, as text and as binary from C, and as text from Sloppy
#   RUNS=11 ./run.sh c
#   SLOPPY=/path/to/another/sloppy ./run.sh program
set -u
guard_seconds=3600
. "$(dirname "$0")/../../compiler/tests/guard.sh"
cd "$(dirname "$0")/../../compiler"
what=${1:-all}
runs=${RUNS:-7}
only=${ROWS:-0}
work=$PWD/build/sql-bench
mkdir -p "$work"
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$PWD/build/xdg}

container=
clean_up() { [ -n "$container" ] && docker rm -f "$container" >/dev/null; }
trap clean_up EXIT
if [ -z "${DATABASE_URL:-}" ]; then
    container=$(docker run -d --memory 1g --memory-swap 1g --cpus 2 -e POSTGRES_PASSWORD=sloppy -p 127.0.0.1::5432 postgres:17-alpine) || exit 1
    for _ in $(seq 1 300); do
        docker exec "$container" pg_isready -h 127.0.0.1 -U postgres >/dev/null 2>&1 && break
        sleep 0.1
    done
    DATABASE_URL="postgres://postgres:sloppy@$(docker port "$container" 5432/tcp | head -1)/postgres"
fi
export DATABASE_URL
load() { echo "load average: $(cut -d' ' -f1-3 /proc/loadavg)"; }

if [ "$what" = formats ]; then
    clang -O2 -o "$work/formats_pg" ../benchmarks/sql/formats_pg.c $(pkg-config --cflags --libs libpq) || exit 1
    "${SLOPPY:-$PWD/build/sloppy}" build --release -o "$work/formats" ../benchmarks/sql/formats.slop || exit 1
    load
    echo "## From C"
    "$work/formats_pg" "$DATABASE_URL" "$runs" "${ROWS:-100000}" || exit 1
    load
    echo "## From Sloppy, as text: type, rows, median ms, fastest ms"
    "$work/formats" "$runs" "${ROWS:-100000}" || exit 1
    load
    exit 0
fi

echo "# table, rows, case, way, median ms, fastest ms"
if [ "$what" = all ] || [ "$what" = program ]; then
    sloppy=${SLOPPY:-$PWD/build/sloppy}
    "$sloppy" build --release -o "$work/insert" ../benchmarks/sql/insert.slop || exit 1
    "$sloppy" build --release -o "$work/insert_sqlite" ../benchmarks/sql/insert_sqlite.slop || exit 1
    load
    echo "## PostgreSQL, from Sloppy"
    "$work/insert" "$runs" "$only" || exit 1
    load
    echo "## SQLite, from Sloppy, in a file"
    "$work/insert_sqlite" "$runs" "$only" "$work/insert.db" || exit 1
    load
    echo "## SQLite, from Sloppy, in memory"
    "$work/insert_sqlite" "$runs" "$only" ":memory:" || exit 1
    load
fi
if [ "$what" = all ] || [ "$what" = c ]; then
    # The system's libpq and SQLite, as a program links them.
    clang -O2 -o "$work/candidates_pg" ../benchmarks/sql/candidates_pg.c $(pkg-config --cflags --libs libpq) || exit 1
    clang -O2 -o "$work/candidates_sqlite" ../benchmarks/sql/candidates_sqlite.c $(pkg-config --cflags --libs sqlite3) || exit 1
    load
    echo "## PostgreSQL, from C"
    "$work/candidates_pg" "$DATABASE_URL" "$runs" "$only" || exit 1
    load
    echo "## SQLite, from C, in a file"
    "$work/candidates_sqlite" "$work/candidates.db" "$runs" "$only" || exit 1
    load
    echo "## SQLite, from C, in memory"
    "$work/candidates_sqlite" ":memory:" "$runs" "$only" || exit 1
    load
fi
