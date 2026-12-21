#!/usr/bin/env bash
# build.sh SDK OBJECTS PROGRAM.c|PROGRAM.ll OUT.wasm: a program as the compiler in the page wrote it, compiled and linked as src/build.ts
# does in the page, with a wasi-sdk's clang in place of the page's: C (`emit-c`) with the flags and the objects build.ts chooses, or LLVM IR
# (`emit-ll`) with what its `; sloppy-link:` line names. OBJECTS is what ../../objects.sh made.
set -euo pipefail
sdk=$1
objects=$2
source=$3
out=$4
link=(-lwasi-emulated-getpid -lsetjmp -Wl,-z,stack-size=8388608 -Wl,--max-memory=536870912 -lm -o "$out")
case $source in
*.ll)
  linked=("$objects/sloppy.o")
  for name in $(sed -n '1s/^; sloppy-link://p' "$source"); do
    case $name in
    unicode) linked+=("$objects/sl_unicode.o") ;;
    cut) linked+=("$objects/cut.o") ;;
    decimal) linked+=("$objects/decimal.o") ;;
    tasks) linked+=("$objects/tasks_ir.o") ;;
    tests) linked+=("$objects/tests.o") ;;
    words) linked+=("$objects/words.o") ;;
    rules) linked+=("$objects/rules.o") ;;
    sqlite-extension) linked+=("$objects/sl_sqlite_decimal.o") ;;
    sqlite*) linked+=("$objects/$name.o") ;;
    *) linked+=("$objects/sl_$name.o") ;;
    esac
  done
  exec "$sdk/bin/clang" --target=wasm32-wasip1 -w -O0 "$source" "${linked[@]}" "${link[@]}"
  ;;
*.c)
  linked=("$objects/sloppy.o")
  flags=()
  grep -q '^#include "sloppy_sqlite.h"' "$source" && linked+=("$objects/sqlite3.o")
  grep -q '^#define SL_SQLITE_DECIMAL$' "$source" && linked+=("$objects/sl_sqlite_decimal.o")
  grep -qE '\bsl_(unicode|grapheme)_\w+\(' "$source" && linked+=("$objects/sl_unicode.o")
  if grep -q '^#define SLOPPY_USES_TASKS$' "$source"; then
    linked+=("$objects/tasks.o")
    flags+=(-Dmain=sl_program_main)
  fi
  for name in $(sed -n 's/^#include "\([A-Za-z0-9_]*\)\.h"$/\1/p' "$source"); do
    case $name in sloppy*|tasks) continue ;; esac
    [ -f "$objects/$name.o" ] && linked+=("$objects/$name.o")
  done
  exec "$sdk/bin/clang" --target=wasm32-wasip1 -D_WASI_EMULATED_GETPID -mllvm -wasm-enable-sjlj -std=gnu11 -w -g0 -O0 -D_GNU_SOURCE -fwrapv \
    "-I$objects" "-I$(dirname "$source")" "${flags[@]}" "$source" "${linked[@]}" "${link[@]}"
  ;;
esac
