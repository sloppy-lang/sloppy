#!/usr/bin/env bash
# `sloppy build --target`: what it makes, what it refuses, and that it stays out of what's built for this machine. A program built for here can be run, and the rest are only looked at.
set -u
guard_seconds=280
. "$(dirname "$0")/../guard.sh"
test_area=cross
compiler=$(cd "$(dirname "$0")/../.." && pwd)
cd "$compiler"
. tests/target_kit.sh
sloppy=$compiler/build/sloppy
here=$compiler/tests/cross
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
# Sloppy's cache starts empty, but zig's is shared: a `zig` that's a version manager keeps the toolchain it downloads there, and an empty one fetched it again each run.
zig_cache=${XDG_CACHE_HOME:-$HOME/.cache}/zig
mkdir -p "$zig_cache" "$work/cache"
ln -s "$zig_cache" "$work/cache/zig"
export XDG_CACHE_HOME=$work/cache

says() { file "$1" 2>/dev/null | grep -q "$2"; }
refuses() { # what to call it, what it has to say, then the arguments
    local what=$1 wanted=$2
    shift 2
    if "$sloppy" build "$@" >"$work/out" 2>&1; then
        fail "$what: it built"
    elif grep -q "$wanted" "$work/out"; then
        pass "$what"
    else
        fail "$what: $(cat "$work/out")"
    fi
}

musl=$(uname -m)-linux-musl
if target_kit "$musl"; then
    "$sloppy" build --release --target "$musl" -o "$work/here" "$here/tool.slop" 2>"$work/err" || cat "$work/err"
    check "a musl build is static" says "$work/here" "statically linked\|static-pie"
    is "and it runs" "hello 12 9 listened" "$("$work/here" 2>&1)"
    refuses "a window needs this machine's SDL" "this machine's" --target "$musl" -o "$work/x" "$here/window.slop"
    refuses "TLS needs this machine's OpenSSL" "OpenSSL.* needs a library of this machine's\|needs openssl, and only this machine's" --target "$musl" -o "$work/x" "$here/secure.slop"
else
    no_target_kit "a musl build"
fi
if target_kit aarch64-linux-musl; then
    "$sloppy" build --release --target aarch64-linux-musl -o "$work/arm" "$here/tool.slop" 2>"$work/err" || cat "$work/err"
    check "ARM Linux" says "$work/arm" "ARM aarch64"
else
    no_target_kit "ARM Linux"
fi
refuses "a sanitizer" "a sanitizer can't" --sanitize --target "$musl" -o "$work/x" "$here/tool.slop"
refuses "with --static" "static already" --static --target "$musl" -o "$work/x" "$here/tool.slop"

# goes with the C path: a Mac, which it builds for with zig. The kit has no runtime for one, and a build for it says so
# (src/backend_kit_no_c_test.odin).
if has_c_path && ! command -v zig >/dev/null; then
    skip "a Mac: there's no zig to build with"
elif has_c_path; then
    "$sloppy" build --release --target aarch64-macos -o "$work/mac" "$here/tool.slop" 2>"$work/err" || cat "$work/err"
    check "Apple Silicon" says "$work/mac" "Mach-O 64-bit arm64"
    if command -v llvm-objdump >/dev/null; then
        check "signed, as Apple Silicon won't run it otherwise" bash -c "llvm-objdump --macho --private-headers '$work/mac' | grep -q LC_CODE_SIGNATURE"
    else
        skip "whether it's signed: there's no llvm-objdump"
    fi
    refuses "a window on a Mac" "only this machine's" --target aarch64-macos -o "$work/x" "$here/window.slop"
    refuses "TLS on a Mac" "only this machine's" --target aarch64-macos -o "$work/x" "$here/secure.slop"
    refuses "an Intel Mac, which has no context switch yet" "context switch" --target x86_64-macos -o "$work/x" "$here/tool.slop"
fi

# The same cache, afterwards, and what's built for here is still for here.
"$sloppy" build --release -o "$work/native" "$here/tool.slop" 2>"$work/err" || cat "$work/err"
is "built for here again, nothing's mixed up" "hello 12 9 listened" "$("$work/native" 2>&1)"
finish_tests
