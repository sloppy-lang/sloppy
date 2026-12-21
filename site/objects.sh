#!/usr/bin/env bash
# objects.sh SDK OUT SQLITE_DIR: the runtime, the scheduler and the libraries with C of their own, compiled for a page to link a program
# against, into OUT, with the headers a program's C reads beside them and c-sigs.ll, the table `sloppy emit-ll` narrows its calls into C by.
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
# that imports one is told its header isn't found.
libraries="sl_binary sl_crypto sl_gzip sl_regex sl_system sl_time"
on_tasks="sl_gzip"
cp "$compiler"/runtime/{sloppy.h,tasks.h,sloppy_sqlite.h,sloppy_db.h,sl_decimal.h} "$out/"
for library in $libraries; do cp "$compiler/lib/$library.h" "$out/"; done

cc=("$sdk/bin/clang" --target=wasm32-wasip1 -D_WASI_EMULATED_GETPID -mllvm -wasm-enable-sjlj
  -std=gnu11 -w -g0 -O2 -D_GNU_SOURCE "-I$out" -ffunction-sections -fdata-sections)
tasks=(-fwrapv -fstack-clash-protection -DSLOPPY_USES_TASKS)
"${cc[@]}" -fwrapv -DSL_TRACE -c "$compiler/runtime/sloppy.c" -o "$out/sloppy.o"
"${cc[@]}" "${tasks[@]}" -DSL_WASM_JSPI -c "$compiler/runtime/tasks.c" -o "$out/tasks.o"
# The same for a program written as LLVM IR, whose functions, closures among them, take and give words: see SL_CLOSURE_RUN in tasks.h.
"${cc[@]}" "${tasks[@]}" -DSL_WASM_JSPI -DSL_CLOSURE_WORDS -c "$compiler/runtime/tasks.c" -o "$out/tasks_ir.o"
# The runner of a file of tests written as LLVM IR, which is its `main`: called by the scheduler's, as tasks.c's SL_WASM_JSPI has it.
"${cc[@]}" "${tasks[@]}" -DSL_CLOSURE_WORDS -Dmain=sl_program_main -c "$compiler/runtime/sl_tests.c" -o "$out/tests.o"
# Unicode text, for a program that calls `lower`, `trim`, `normalize`, `graphemes` or a `Char` question: see sl_unicode.c.
"${cc[@]}" "-I$compiler/runtime" -c "$compiler/runtime/sl_unicode.c" -o "$out/sl_unicode.o"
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
# What a program written as LLVM IR (`sloppy emit-ll`, Run's other route: see src/build.ts) links besides, which C has in the program
# itself: `debug` with a limit, and decimals.
"${cc[@]}" -include string.h -include "$compiler/runtime/sloppy.h" -include "$compiler/runtime/cut.c" -c "$compiler/runtime/cut_out.c" -o "$out/cut.o"
"${cc[@]}" "-I$compiler/runtime" -c "$compiler/runtime/sl_decimal_ir.c" -o "$out/decimal.o"
# And on wasm32, where C's addresses are 4 bytes, what fills such a program's lists of strings: see sl_list_words.c.
"${cc[@]}" "-I$compiler/runtime" -c "$compiler/runtime/sl_list_words.c" -o "$out/words.o"
# What reads the questions and writes the answers of a program of rules written as LLVM IR: see sl_rules_ir.c.
"${cc[@]}" "-I$compiler/runtime" -c "$compiler/runtime/sl_rules_ir.c" -o "$out/rules.o"
./c-sigs.sh "$sdk/bin/clang" "$out/c-sigs.ll" $libraries
