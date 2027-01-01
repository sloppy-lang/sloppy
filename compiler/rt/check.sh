#!/usr/bin/env bash
# Holds the runtime's layouts in rt/abi to what runtime/sloppy.h and runtime/tasks.h tell C.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
odin run rt/abi/check -out:"$work/check" >"$work/check.c"
"${CC:-clang}" -std=gnu11 -fsyntax-only -Iruntime "$work/check.c"
echo "rt/abi: $(grep -c _Static_assert "$work/check.c") layouts and numbers are the same in C"
