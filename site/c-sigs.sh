#!/usr/bin/env bash
# c-sigs.sh CLANG OUT [LIBRARY...]: what the runtime's and the libraries' C functions take and give on wasm32, as clang compiles them for the page,
# for `sloppy emit-ll --c-sigs OUT` (compiler/src/backend_lab_ll_build.odin): clang's own `define` and `declare` lines, its struct types, and
# what its data narrower than a word is (`@sl_where = global ptr`).
# CLANG is wasi-sdk's. toolchain.sh runs it; so can a test with wasi-sdk. The SQLite driver's functions are in it only where SQLite's
# sqlite3.h is in OUT's directory.
set -euo pipefail
cd "$(dirname "$0")"
compiler=$PWD/../compiler
clang=$1
out=$2
shift 2
work=$(mktemp -d "${TMPDIR:-/tmp}/c-sigs.XXXXXX")
trap 'rm -rf "$work"' EXIT
cc=("$clang" --target=wasm32-wasip1 -D_WASI_EMULATED_GETPID -mllvm -wasm-enable-sjlj -std=gnu11 -w -g0 -O0 -D_GNU_SOURCE -fwrapv
  "-I$compiler/runtime" "-I$compiler/lib" -S -emit-llvm)
# libc's functions the lowering calls by name, whose addresses make clang declare them.
cat > "$work/libc.c" <<'C'
#include <math.h>
#include <stdlib.h>
#include <string.h>
void *sl_c_sigs_libc[] = {memcpy, memmove, memset, memcmp, strlen, malloc, calloc, realloc, free, abort,
  sqrt, cbrt, pow, exp, exp2, expm1, log, log2, log10, log1p, sin, cos, tan, asin, acos, atan, atan2, sinh, cosh, tanh, hypot,
  floor, ceil, round, trunc, fmod, fabs};
C
{
  "${cc[@]}" -DSL_TRACE -o - "$compiler/runtime/sloppy.c"
  "${cc[@]}" -o - "$compiler/runtime/sl_unicode.c"
  "${cc[@]}" -fstack-clash-protection -DSLOPPY_USES_TASKS -DSL_WASM_JSPI -o - "$compiler/runtime/tasks.c"
  "${cc[@]}" -DSLOPPY_USES_TASKS -DSL_CLOSURE_WORDS -Dmain=sl_program_main -o - "$compiler/runtime/sl_tests.c"
  "${cc[@]}" -include string.h -include "$compiler/runtime/sloppy.h" -include "$compiler/runtime/cut.c" -o - "$compiler/runtime/cut_out.c"
  "${cc[@]}" -o - "$compiler/runtime/sl_decimal_ir.c"
  "${cc[@]}" -o - "$compiler/runtime/sl_list_words.c"
  "${cc[@]}" -o - "$compiler/runtime/sl_rules_ir.c"
  # The SQLite driver, as objects.sh compiles it, with tasks and `notify` and without, if SQLite's sqlite3.h is beside OUT, as objects.sh puts it.
  if [ -f "$(dirname "$out")/sqlite3.h" ]; then
    ./sqlite-driver.sh > "$work/sqlite.c"
    "${cc[@]}" "-I$(dirname "$out")" -DSL_SQLITE_DECIMAL -o - "$work/sqlite.c"
    "${cc[@]}" "-I$(dirname "$out")" -DSL_SQLITE_DECIMAL -fstack-clash-protection -DSLOPPY_USES_TASKS -DSL_CLOSURE_WORDS -DSLOPPY_USES_NOTIFY -o - "$work/sqlite.c"
  fi
  # As objects.sh compiles them: a library that runs tasks of its own, with the scheduler's flag.
  for library in "$@"; do
    flags=()
    [ "$library" = sl_gzip ] && flags=(-DSLOPPY_USES_TASKS)
    "${cc[@]}" "${flags[@]}" -o - "$compiler/lib/$library.c"
  done
  "${cc[@]}" -o - "$work/libc.c"
} | grep -E '^(define |declare |%(struct|union)\.[A-Za-z0-9_.]* = type |@[A-Za-z_][A-Za-z0-9_]* = [a-z_ ()]*global (ptr|i32|i16|i8) )' |
  grep -vE '^@[A-Za-z0-9_]+ = (internal|private)' |
  sed -E 's/ *\{$//; s/( #[0-9]+)+$//; s/^(@[A-Za-z0-9_]+) = [a-z_ ()]*global (ptr|i32|i16|i8) .*/\1 = global \2/' | LC_ALL=C sort -u > "$out"
