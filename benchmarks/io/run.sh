#!/usr/bin/env bash
# What was measured to decide about io_uring, for sloppy-dev's plans/simulation-plan.md stage 7: where an HTTP request's and a file system call's time goes, and what each way of
# asking the kernel does to it. About 15 minutes, and the numbers are only worth reading from a machine that's otherwise quiet: every row has the load average beside it.
#   BUILD=dir ./run.sh            everything, into results/
#   BUILD=dir ./run.sh files      or only some of: calls, http, files
#   BASE=path/to/sloppy           an earlier compiler, for files.slop built by it as `base` beside this one's
#   TREE=dir                      where files.slop makes its tree, which decides the file system that gets asked, instead of BUILD/tree
# It needs clang, liburing for the three experiments in ../http/experiments, and cores 16-21. perf and strace aren't on the machine this was written on, so the counts come
# from ../http/syscount.c and the times from /proc.
set -u -o pipefail
guard_seconds=3600
. "$(dirname "$0")/../../compiler/tests/guard.sh"
cd "$(dirname "$0")"
build=${BUILD:?a directory for the binaries}
sloppy=${SLOPPY:-$PWD/../../compiler/build/sloppy}
rounds=${ROUNDS:-5}
tree=${TREE:-$build/tree}
mkdir -p "$build/tmp" results
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$build/cache} TMPDIR=$build/tmp
parts=${*:-calls http files}

clang -O2 sysc.c -o "$build/sysc" || exit 1
clang -O2 -pthread fsops.c -o "$build/fsops" || exit 1
clang -O2 rusage.c -o "$build/rusage" || exit 1
clang -O2 -pthread ../http/loadgen.c -o "$build/loadgen" || exit 1
clang -O2 ../http/syscount.c -o "$build/syscount" || exit 1
clang -O2 ../http/c/server.c -o "$build/c-server" || exit 1
for name in c_uring c_uring_recv c_uring_multishot; do
    clang -O2 "../http/experiments/$name.c" -luring -o "$build/${name//_/-}" || exit 1
done
"$sloppy" build --release -o "$build/sloppy-server" ../http/sloppy/server.slop || exit 1
"$sloppy" build --release -o "$build/files" files.slop || exit 1
[ -z "${BASE:-}" ] || "$BASE" build --release -o "$build/files-base" files.slop || exit 1

for part in $parts; do
    case $part in
    calls)
        { cut -d' ' -f1-3 /proc/loadavg; taskset -c 16 "$build/sysc"; } | tee results/sysc.txt
        "$build/files" "$tree" 1 1 >/dev/null || exit 1
        { cut -d' ' -f1-3 /proc/loadavg; taskset -c 16-19 "$build/fsops" "$tree/d0/f0.txt"; } | tee results/fsops.txt
        ;;
    http)
        for connections in 64 1024 4096; do
            BUILD=$build ./http.sh "$rounds" "$connections" /plaintext "c=18086=$build/c-server" "c-uring=18089=$build/c-uring" "c-uring-recv=18091=$build/c-uring-recv" \
                "c-uring-multishot=18090=$build/c-uring-multishot" "sloppy=18081=$build/sloppy-server" | tee "results/http-$connections.tsv"
        done
        BUILD=$build ./http.sh "$rounds" 64 /work "c=18086=$build/c-server" "sloppy=18081=$build/sloppy-server" | tee results/http-work-64.tsv
        BUILD=$build CONNECTIONS=64 ../http/syscalls.sh sloppy c | tee results/http-syscalls.tsv
        ;;
    files)
        builds=("quick=$build/files")
        [ -z "${BASE:-}" ] || builds=("base=$build/files-base" "${builds[@]}")
        RUSAGE=$build/rusage ./files.sh "$tree" "$rounds" "${builds[@]}" | tee results/files.tsv
        for name in "${builds[@]}"; do
            "$build/syscount" "$build/tmp/calls.txt" -- "${name#*=}" "$tree" 8 5 >/dev/null
            sort -rn "$build/tmp/calls.txt" | awk -v name="${name%%=*}" '{printf "%s\t%s\t%.2f\n", name, $2, $1 / 20100}' | head -12
        done | tee results/files-syscalls.tsv
        ;;
    esac
done
