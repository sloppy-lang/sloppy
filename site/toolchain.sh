#!/usr/bin/env bash
# What a page needs to compile and run a program by itself, put in public/toolchain/ for the built site to serve:
#
#   llvm-HASH-N.wasm    clang and wasm-ld as one WebAssembly module, from the npm package @yowasp/clang, as package.json pins it
#   sysroot-HASH-N.tar  what that clang reads: C's headers and libc, the runtime's headers, and the runtime, the scheduler, SQLite and the
#                       libraries that have C of their own, compiled here ahead of time
#   toolchain.json      their names and sizes, which the build reads into the page
#
# Each is cut into pieces of 20 MiB, numbered from 0, as some hosts take no file over 25 MiB (Cloudflare Pages is one). The page
# joins them as they arrive.
#
# The objects are built with wasi-sdk, which `compiler/sql/deps.sh wasm` fetches into compiler/build/, with the flags
# `sloppy build --target wasm32-wasi` gives a debug build's (compiler/src/main.odin and libraries.odin), but for two things: no debugging
# information, which nothing in a page reads, and the scheduler is built with SL_WASM_JSPI, so tasks switch through the browser and
# not through `wasm-opt`. libc is wasi-sdk's too, as the objects were compiled against it. Clang's own headers are the package's, as
# they belong to the clang that reads them.
#
# Run it again after a change to compiler/runtime or compiler/lib. `bun run build` then finds what's here.
set -euo pipefail
cd "$(dirname "$0")"
compiler=$PWD/../compiler
package=$PWD/node_modules/@yowasp/clang/gen
[ -f "$package/llvm.core.wasm" ] || { echo "there's no @yowasp/clang in node_modules: bun install" >&2; exit 1; }

"$compiler/sql/deps.sh" wasm
sqlite=$("$compiler/sql/deps.sh" amalgamation)
sdk=$compiler/build/wasi-sdk
libc=$sdk/share/wasi-sysroot

stage=$PWD/.astro/toolchain
out=$PWD/public/toolchain
rm -rf "$stage" "$out"
mkdir -p "$stage/usr/include" "$stage/usr/lib/wasm32-wasip1" "$stage/usr/lib/wasm32-unknown-wasip1" "$stage/sloppy" "$out"

# Clang's headers for C on any machine, and for WebAssembly. The rest of the package's 30 MB is C++ and other processors.
tar -xf "$package/llvm-resources.tar" -C "$stage/usr" --wildcards \
  'include/std*.h' 'include/__std*.h' 'include/float.h' 'include/__float*.h' 'include/limits.h' 'include/iso646.h' \
  'include/inttypes.h' 'include/tgmath.h' 'include/varargs.h' 'include/wasm_simd128.h' 'include/unwind.h'
# wasi-libc's, without the C++ library that's in two directories beside them.
tar -C "$libc/include" --exclude=wasm32-wasip1/eh --exclude=wasm32-wasip1/noeh -cf - wasm32-wasip1 | tar -xf - -C "$stage/usr/include"
# What a link names: `-lc` and `-lm` always, and the two `sloppy build` adds.
for lib in crt1-command.o libc.a libm.a libsetjmp.a libwasi-emulated-getpid.a; do
  cp "$libc/lib/wasm32-wasip1/$lib" "$stage/usr/lib/wasm32-wasip1/"
done
cp "$sdk"/lib/clang/*/lib/wasm32-unknown-wasip1/libclang_rt.builtins.a "$stage/usr/lib/wasm32-unknown-wasip1/"

# The libraries with C that builds for WASI. The others need sockets, signals, processes or a library that isn't here, and a program
# that imports one is told its header isn't found.
libraries="sl_binary sl_crypto sl_gzip sl_regex sl_system sl_time"
on_tasks="sl_gzip"
cp "$compiler"/runtime/{sloppy.h,tasks.h,sloppy_sqlite.h,sloppy_db.h,sl_decimal.h} "$sqlite/sqlite3.h" "$stage/sloppy/"
for library in $libraries; do cp "$compiler/lib/$library.h" "$stage/sloppy/"; done

cc=("$sdk/bin/clang" --target=wasm32-wasip1 -D_WASI_EMULATED_GETPID -mllvm -wasm-enable-sjlj
  -std=gnu11 -w -g0 -O2 -D_GNU_SOURCE "-I$stage/sloppy" -ffunction-sections -fdata-sections)
tasks=(-fwrapv -fstack-clash-protection -DSLOPPY_USES_TASKS)
"${cc[@]}" -fwrapv -DSL_TRACE -c "$compiler/runtime/sloppy.c" -o "$stage/sloppy/sloppy.o"
"${cc[@]}" "${tasks[@]}" -DSL_WASM_JSPI -c "$compiler/runtime/tasks.c" -o "$stage/sloppy/tasks.o"
# Unicode text, for a program that calls `lower`, `trim`, `normalize`, `graphemes` or a `Char` question: see sl_unicode.c.
"${cc[@]}" "-I$compiler/runtime" -c "$compiler/runtime/sl_unicode.c" -o "$stage/sloppy/sl_unicode.o"
"${cc[@]}" -DSQLITE_THREADSAFE=2 -DSQLITE_DQS=0 -DSQLITE_OMIT_LOAD_EXTENSION -DSQLITE_OMIT_DEPRECATED -DSQLITE_DEFAULT_FOREIGN_KEYS=1 \
  -DSQLITE_ENABLE_MATH_FUNCTIONS -DSQLITE_OMIT_WAL -DSQLITE_OMIT_SHARED_CACHE -c "$sqlite/sqlite3.c" -o "$stage/sloppy/sqlite3.o"
# SQLite's decimal extension, for a program whose schema has a decimal column.
"${cc[@]}" -c "$compiler/runtime/sl_sqlite_decimal.c" -o "$stage/sloppy/sl_sqlite_decimal.o"
for library in $libraries; do
  flags=()
  case " $on_tasks " in *" $library "*) flags=("${tasks[@]}") ;; esac
  "${cc[@]}" "${flags[@]}" -c "$compiler/lib/$library.c" -o "$stage/sloppy/$library.o"
done

# The same bytes from the same inputs, so its name only changes when what's in it does.
tar --format=ustar --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner -C "$stage" -cf "$stage.tar" usr sloppy

# Named for what's in them, so a host can let a browser keep them for good.
# Prints what toolchain.json says of one: its pieces' names and its whole size.
pieces() {
  local base
  base=$1-$(sha256sum "$2" | cut -c1-12)
  split -b 20M -d -a 1 --additional-suffix=".$3" "$2" "$out/$base-"
  echo "{ \"files\": [$(cd "$out" && ls "$base"-* | sed 's/.*/"&"/' | paste -sd, | sed 's/,/, /g')], \"bytes\": $(stat -c %s "$2") }"
}
llvm=$(pieces llvm "$package/llvm.core.wasm" wasm)
sysroot=$(pieces sysroot "$stage.tar" tar)
rm "$stage.tar"
echo "{ \"llvm\": $llvm, \"sysroot\": $sysroot }" > "$out/toolchain.json"
cat "$out/toolchain.json"
