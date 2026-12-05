#!/usr/bin/env bash
# Where a server spends its CPU time, under the same load as the benchmark. Prints a table with the share of samples per function.
#   ./profile.sh /plaintext 64             the Sloppy server
#   SERVER=c ./profile.sh /plaintext 64    the C server, which is the only other one this works on: Bun's and Go's symbols don't resolve this way
set -u
guard_seconds=600
. "$(dirname "$0")/../../compiler/tests/guard.sh"
cd "$(dirname "$0")"
build=${BUILD:-$PWD/build}
ulimit -c 0
export XDG_CACHE_HOME=$build/cache TMPDIR=$build/tmp
clang -O2 -shared -fPIC prof.c -ldl -o "$build/prof.so" || exit 1
route=${1:-/plaintext}
connections=${2:-64}
server=${SERVER:-sloppy}
port=18081
[ "$server" = c ] && port=18086
binary=$build/$server-server
samples=$build/samples-$server.txt
symbols=$build/symbols-$server.txt
PROF_EXIT_ON_TERM=1 PROF_OUT=$samples LD_PRELOAD=$build/prof.so taskset -c 16 prlimit --as=4294967296 "$binary" >/dev/null 2>&1 &
pid=$!
sleep 0.5
args=(-u "$route")
if [ "$route" = /work ]; then
    body=$(cat work-body.txt)
    args=(-m POST -u /work -b "$body"$'\n')
fi
taskset -c 18-21 "$build/loadgen" -p "$port" -c "$connections" -t 4 -d 8 -w 1 "${args[@]}"
kill -TERM "$pid"
sleep 0.5
kill -KILL "$pid" 2>/dev/null
wait "$pid" 2>/dev/null
total=$(wc -l <"$samples")
echo "$total samples, on $route at $connections connections"
awk -F'\t' '$2 ~ /^\+/ {print $2}' "$samples" | sort | uniq -c | while read -r n offset; do
    name=$(addr2line -f -e "$binary" "${offset#+}" | head -1)
    echo "$n $name"
done >"$symbols"
awk -F'\t' '$2 !~ /^\+/ {print $2}' "$samples" | sort | uniq -c | awk '{print $1, $2}' >>"$symbols"
awk -v total="$total" '{sum[$2] += $1} END {for (name in sum) printf "%5.1f%%  %s\n", sum[name] * 100 / total, name}' "$symbols" | sort -rn | head -"${3:-25}"
