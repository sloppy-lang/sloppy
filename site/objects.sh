#!/usr/bin/env bash
# objects.sh SDK OUT SQLITE_DIR: the runtime, SQLite and the C of std's packages, compiled for a page to link a program against, into OUT, with
# c-sigs.ll, the table `sloppy emit-ll` narrows its calls into C by.
# SDK is a wasi-sdk (compiler/sql/deps.sh wasm fetches one into compiler/build/wasi-sdk). SQLITE_DIR has SQLite's sqlite3.h and either
# its amalgamation's sqlite3.c, which is compiled as the page has it, or a sqlite3.o already built for WASI (compiler/sql/lib/wasm's), which
# is copied.
#
# toolchain.sh runs it for the page. tests/route.sh runs it to build programs as the page does, outside a browser.
set -euo pipefail
cd "$(dirname "$0")"
compiler=$PWD/../compiler
sdk=$1
out=$2
sqlite=$3
mkdir -p "$out"

cp "$compiler"/runtime/{sloppy.h,tasks.h} "$out/"

./runtime.sh "$sdk/bin/clang" "$out"
cp "$sqlite/sqlite3.h" "$out/"
if [ -f "$sqlite/sqlite3.c" ]; then
  "$sdk/bin/clang" --target=wasm32-wasip1 -std=gnu11 -w -g0 -O2 -ffunction-sections -fdata-sections -DSQLITE_THREADSAFE=2 -DSQLITE_DQS=0 -DSQLITE_OMIT_LOAD_EXTENSION -DSQLITE_OMIT_DEPRECATED -DSQLITE_DEFAULT_FOREIGN_KEYS=1 \
    -DSQLITE_ENABLE_MATH_FUNCTIONS -DSQLITE_OMIT_WAL -DSQLITE_OMIT_SHARED_CACHE -c "$sqlite/sqlite3.c" -o "$out/sqlite3.o"
else
  cp "$sqlite/sqlite3.o" "$out/"
fi
# The C of std's packages too, which the compiler prepares, into OUT/std.
./c-sigs.sh "$sdk/bin/clang" "$out/c-sigs.ll" "$out/runtime.ll"
rm "$out/runtime.ll"
