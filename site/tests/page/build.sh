#!/usr/bin/env bash
# build.sh SDK OBJECTS PROGRAM.ll OUT.wasm: a program as the compiler in the page wrote it (`emit-ll`), compiled and linked as src/build.ts does
# in the page, with a wasi-sdk's clang in place of the page's, and with what its `; sloppy-link:` line names. OBJECTS is what ../../objects.sh made.
set -euo pipefail
sdk=$1
objects=$2
source=$3
out=$4
link=(-lwasi-emulated-getpid -lsetjmp -Wl,-z,stack-size=8388608 -Wl,--max-memory=536870912 -lm -o "$out")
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
