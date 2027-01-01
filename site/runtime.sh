#!/usr/bin/env bash
# runtime.sh CLANG OUT: the runtime for a page to link a program against, as OUT/runtime.o, and LLVM's text of it as OUT/runtime.ll, which says what
# its functions take and give on wasm32: see c-sigs.sh. It's in Odin, and compiler/kit/prepare makes one object of all of it, as it does for a kit. The
# linker leaves out what a program doesn't use. CLANG is wasi-sdk's, which compiles the text.
#
# objects.sh runs it for the page. compiler/tests/wasm/test.sh does too, for the text.
set -euo pipefail
cd "$(dirname "$0")"
clang=$1
out=$2
mkdir -p "$out"
work=$(mktemp -d "${TMPDIR:-/tmp}/runtime.XXXXXX")
trap 'rm -rf "$work"' EXIT
odin build ../compiler/kit/prepare -o:minimal "-out:$work/prepare"
"$work/prepare" ../compiler/rt "$work" wasm32-wasip1 --clang "$clang" --text plain
mv "$work/plain.o" "$out/runtime.o"
mv "$work/plain.ll" "$out/runtime.ll"
