#!/usr/bin/env bash
# Hits a second from `import std/cache`, from one core and from eight: run.sh [MILLIONS_PER_CORE] [KEYS]. It says the load average beside the numbers, since they
# depend on what else the machine is doing.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
sloppy=${SLOPPY:-$here/../../compiler/build/sloppy}
build=${BUILD:-$here/build}
mkdir -p "$build"
"$sloppy" build --release -o "$build/hits" "$here/hits.slop"
echo "load average: $(cut -d' ' -f1-3 /proc/loadavg), $(nproc) cores"
for cores in 1 8; do
    nice -n 19 timeout -k 5 300 "$build/hits" "$cores" "${1:-5}" "${2:-1000}"
done
