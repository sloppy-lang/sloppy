#!/usr/bin/env bash
# Compares compressors at the shape `http.gzip()` is used in: run.sh [PIECE_BYTES] [ROUNDS].
# Needs zlib, zlib-ng and libdeflate's headers. One pinned core, and CPU time, so other work on the machine matters less.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
build=${BUILD:-$here/build}
core=${CORE:-20}
piece=${1:-65536}
rounds=${2:-5}
mkdir -p "$build"
[ -f "$build/corpus/rows.json" ] || python3 "$here/corpus.py" "$build/corpus" "$here/../../compiler"
clang -std=gnu2x -O2 -g -I"$here/stub" -I"$here/../../compiler/lib" "$here/compare.c" "$here/../../compiler/lib/sl_gzip.c" -lz -lz-ng -ldeflate -o "$build/compare"
for name in rows.json logs.txt code.txt noise.bin; do
    echo "== $name, pieces of $piece bytes"
    systemd-run --user --scope --quiet -p MemoryMax=4G -p MemorySwapMax=0 taskset -c "$core" timeout 300 "$build/compare" "$build/corpus/$name" "$piece" "$rounds"
done
