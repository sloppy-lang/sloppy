#!/usr/bin/env bash
# objects.sh SDK OUT SQLITE_DIR: the runtime and the libraries with C of their own, compiled for a page to link a program against, into OUT,
# with the headers the libraries' C reads and c-sigs.ll, the table `sloppy emit-ll` narrows its calls into C by.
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

# The libraries with C that builds for WASI. The others need sockets, signals, processes or a library that isn't here, and a program
# that imports one is told that it isn't available. One whose package links its C is named as a program imports it, and c-sigs.sh has the compiler prepare
# that, into OUT/std. The rest are compiled here, by the C file's name.
libraries="sl_gzip"
packages="std/binary std/crypto std/regex std/system std/time"
on_tasks="sl_gzip"
cp "$compiler"/runtime/{sloppy.h,tasks.h,sloppy_sqlite.h,sloppy_db.h} "$out/"
for library in $libraries; do cp "$compiler/lib/$library.h" "$out/"; done

cc=("$sdk/bin/clang" --target=wasm32-wasip1 -D_WASI_EMULATED_GETPID -mllvm -wasm-enable-sjlj
  -std=gnu11 -w -g0 -O2 -D_GNU_SOURCE "-I$out" -ffunction-sections -fdata-sections)
tasks=(-fwrapv -fstack-clash-protection -DSLOPPY_USES_TASKS)
./runtime.sh "$sdk/bin/clang" "$out"
cp "$sqlite/sqlite3.h" "$out/"
if [ -f "$sqlite/sqlite3.c" ]; then
  "${cc[@]}" -DSQLITE_THREADSAFE=2 -DSQLITE_DQS=0 -DSQLITE_OMIT_LOAD_EXTENSION -DSQLITE_OMIT_DEPRECATED -DSQLITE_DEFAULT_FOREIGN_KEYS=1 \
    -DSQLITE_ENABLE_MATH_FUNCTIONS -DSQLITE_OMIT_WAL -DSQLITE_OMIT_SHARED_CACHE -c "$sqlite/sqlite3.c" -o "$out/sqlite3.o"
else
  cp "$sqlite/sqlite3.o" "$out/"
fi
# SQLite's decimal extension, for a program whose schema has a decimal column.
"${cc[@]}" -c "$compiler/runtime/sl_sqlite_decimal.c" -o "$out/sl_sqlite_decimal.o"
# The SQLite driver for a program written as LLVM IR, which C has in the program itself (sloppy_sqlite.h, where everything is `static`): the
# headers with their functions given names, as kit/prepare.py makes the native one, for a program with tasks or without, with `notify` or
# without, and with a decimal column or without. Their names are sloppy-link's: see lab_ll_build.
driver=$(mktemp "${TMPDIR:-/tmp}/sqlite_ir.XXXXXX.c")
./sqlite-driver.sh > "$driver"
for name in sqlite sqlite-tasks; do
  flags=()
  [ $name = sqlite-tasks ] && flags=("${tasks[@]}" -DSL_CLOSURE_WORDS)
  for notify in "" -notify; do
    [ -n "$notify" ] && flags+=(-DSLOPPY_USES_NOTIFY)
    "${cc[@]}" "${flags[@]}" "-I$compiler/runtime" -c "$driver" -o "$out/$name$notify.o"
    "${cc[@]}" "${flags[@]}" "-I$compiler/runtime" -DSL_SQLITE_DECIMAL -c "$driver" -o "$out/$name$notify-decimal.o"
  done
done
rm -f "$driver"
for library in $libraries; do
  flags=()
  case " $on_tasks " in *" $library "*) flags=("${tasks[@]}") ;; esac
  "${cc[@]}" "${flags[@]}" -c "$compiler/lib/$library.c" -o "$out/$library.o"
done
./c-sigs.sh "$sdk/bin/clang" "$out/c-sigs.ll" "$out/runtime.ll" $libraries $packages
rm "$out/runtime.ll"
