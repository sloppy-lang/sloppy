#!/usr/bin/env bash
# Builds the compiler itself as WebAssembly, for WASI: build/sloppy.wasm. tests/wasm/run.mjs runs it under Node. See "The compiler as WebAssembly" in docs/internals.md.
#
#   ./build_wasm.sh              as small as Odin makes it, which is what a page should fetch
#   ./build_wasm.sh -o:minimal   anything said is Odin's flags instead, and this one builds quickest
#
# The first time, sql/deps.sh fetches wasi-sdk into build/wasi-sdk and compiles SQLite and libpg_query with it.
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p build
sql/deps.sh wasm
sdk=$PWD/build/wasi-sdk
libc=$sdk/share/wasi-sysroot/lib/wasm32-wasip1
[ $# -gt 0 ] || set -- -o:size
# Odin's own code calls WASI itself, so the libc here is for SQLite and libpg_query alone: what they call, what stands in for the signals, process ids, clocks
# and mmap WASI hasn't got, and setjmp. A stack is 64 KiB unless it's told, where a native one is 8 MiB, and the checker recurses.
PATH="$sdk/bin:$PATH" odin build src -target:wasi_wasm32 -out:build/sloppy.wasm "$@" \
  -extra-linker-flags:"-z stack-size=16777216 $libc/libc.a $libc/libsetjmp.a $libc/libwasi-emulated-signal.a $libc/libwasi-emulated-getpid.a $libc/libwasi-emulated-process-clocks.a $libc/libwasi-emulated-mman.a $(echo "$sdk"/lib/clang/*/lib/wasm32-unknown-wasip1/libclang_rt.builtins.a)"
