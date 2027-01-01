#!/usr/bin/env bash
# c-sigs.sh CLANG OUT RUNTIME [LIBRARY...]: what the runtime's and the libraries' functions take and give on wasm32, for `sloppy emit-ll --c-sigs OUT`
# (compiler/src/backend_lab_ll_build.odin): LLVM's own `define` and `declare` lines for them, clang's struct types, and what data narrower than a word is
# (`@sl_where = global ptr`). RUNTIME is LLVM's text of the runtime, which runtime.sh makes.
# CLANG is wasi-sdk's. toolchain.sh runs it; so can a test with wasi-sdk. The SQLite driver's functions are in it only where SQLite's
# sqlite3.h is in OUT's directory.
#
# After those, what each of the system headers below declares and lays out, as `;facts\tHEADER\tLINE`: what a strict build prepares of a
# system header for this machine (`extern "stdlib.h" { ... }` in a program), prepared for wasm32 by the native compiler (SLOPPY, or
# compiler/build/sloppy) with CLANG, so that `emit-ll` checks a program's own `extern`s against them and lowers their calls, as no C compiler is
# there to read the header. The functions they declare that wasi-libc defines are declared above with the rest.
#
# A LIBRARY is a C file of compiler/lib by its name, as `sl_gzip`, or a package that links its own, as `std/time`. The native compiler prepares a package's
# like a system header's facts. What it says of them is in OUT too, as `;std/sl_time.c/facts.txt\tLINE`, and the objects are beside OUT, in std/sl_time.c.
set -euo pipefail
cd "$(dirname "$0")"
compiler=$PWD/../compiler
sloppy=${SLOPPY:-$compiler/build/sloppy}
clang=$1
out=$2
runtime=$3
shift 3
libraries=() packages=()
for library in "$@"; do
  case $library in std/*) packages+=("$library") ;; *) libraries+=("$library") ;; esac
done
work=$(mktemp -d "${TMPDIR:-/tmp}/c-sigs.XXXXXX")
trap 'rm -rf "$work"' EXIT
# A program in the page can declare from these. Any other system header, emit-ll says the page hasn't prepared.
headers="assert.h ctype.h errno.h fenv.h inttypes.h locale.h math.h stdio.h stdlib.h string.h strings.h time.h uchar.h wchar.h wctype.h
  dirent.h fcntl.h fnmatch.h libgen.h unistd.h sys/stat.h sys/time.h"
# As a kit for another target has it (compiler/src/page_facts.odin): the flags the page compiles C with, and what its C library defines.
mkdir -p "$work/target/runtime"
printf '%s\n' --target=wasm32-wasip1 -D_WASI_EMULATED_GETPID -mllvm -wasm-enable-sjlj -D_GNU_SOURCE >"$work/target/runtime/cflags.txt"
"$(dirname "$clang")/llvm-nm" --defined-only --extern-only --format=just-symbols --quiet "$("$clang" --target=wasm32-wasip1 -print-file-name=libc.a)" |
  grep -v ':$' | grep . | LC_ALL=C sort -u >"$work/target/runtime/libc.names"
# Where a header is, as a place in the facts says it, is from the sysroot's or clang's include directory, and not this machine's.
sysroot=$(cd "$(dirname "$clang")/../share/wasi-sysroot/include/wasm32-wasip1" && pwd -P)
resources=$(cd "$("$clang" -print-resource-dir)/include" && pwd -P)
# shellcheck disable=SC2086
SLOPPY_CC=$clang TMPDIR=$work "$sloppy" __page-facts "$work/target" $headers "${packages[@]}" |
  sed -E "s#\t${sysroot}/#\t#g; s#\t${resources}/#\tclang/#g" >"$work/facts"
[ ! -d "$work/target/std" ] || cp -r "$work/target/std" "$(dirname "$out")/"
{
  for header in $headers; do echo "#include <$header>"; done
  echo "void *sl_c_sigs_headers[] = {"
  awk -F'\t' '$1 == ";facts" && $3 == "export" { print "  " $4 "," }' "$work/facts" | LC_ALL=C sort -u
  echo "};"
} >"$work/headers.c"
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
# The runtime's that take or give a struct, which are here as clang has them from its headers. Odin's text says only that there's an address.
structs="sl_bytes_adopt sl_defer_begin sl_defer_end sl_read_file sl_read_range sl_stdin_all"
echo "#include \"sloppy.h\"
#include \"tasks.h\"
void *sl_c_sigs_structs[] = {${structs// /, }};" >"$work/structs.c"
{
  grep -E '^(define (weak )?dso_local |@[A-Za-z_][A-Za-z0-9_]* = dso_local )' "$runtime" | grep -vE "@(${structs// /|})\("
  "${cc[@]}" -o - "$work/structs.c"
  # The SQLite driver, as objects.sh compiles it, with tasks and `notify` and without, if SQLite's sqlite3.h is beside OUT, as objects.sh puts it.
  if [ -f "$(dirname "$out")/sqlite3.h" ]; then
    ./sqlite-driver.sh > "$work/sqlite.c"
    "${cc[@]}" "-I$(dirname "$out")" -DSL_SQLITE_DECIMAL -o - "$work/sqlite.c"
    "${cc[@]}" "-I$(dirname "$out")" -DSL_SQLITE_DECIMAL -fstack-clash-protection -DSLOPPY_USES_TASKS -DSL_CLOSURE_WORDS -DSLOPPY_USES_NOTIFY -o - "$work/sqlite.c"
  fi
  # As objects.sh compiles them: a library that runs tasks of its own, with the scheduler's flag.
  for library in "${libraries[@]}"; do
    flags=()
    [ "$library" = sl_gzip ] && flags=(-DSLOPPY_USES_TASKS)
    "${cc[@]}" "${flags[@]}" -o - "$compiler/lib/$library.c"
  done
  "${cc[@]}" -o - "$work/libc.c"
  "${cc[@]}" -D_WASI_EMULATED_GETPID -o - "$work/headers.c"
} | grep -E '^(define |declare |%(struct|union)\.[A-Za-z0-9_.]* = type |@[A-Za-z_][A-Za-z0-9_]* = [a-z_ ()]*global (ptr|i32|i16|i8) )' |
  grep -vE '^@[A-Za-z0-9_]+ = (internal|private)' |
  sed -E 's/ *\{$//; s/( #[0-9]+)+$//; s/^(@[A-Za-z0-9_]+) = [a-z_ ()]*global (ptr|i32|i16|i8) .*/\1 = global \2/' | LC_ALL=C sort -u > "$out"
cat "$work/facts" >>"$out"
