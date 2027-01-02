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
    check "with -g, where something runs while it builds" "$sloppy" build -g --target "$musl" -o "$work/symbols" tests/run/comptime_params.slop
    if [ "$musl" = x86_64-linux-musl ]; then
        "$sloppy" build --backend native --release --target "$musl" -o "$work/x64" "$here/tool.slop" 2>"$work/err" || cat "$work/err"
        check "a native musl release is static" says "$work/x64" "statically linked\|static-pie"
        is "and it runs with leak checking" "hello 12 9 listened" "$(SLOPPY_CHECK_LEAKS=1 "$work/x64" 2>&1)"
    fi
    refuses "a window can't be static" "linux-gnu\`.*A program with a window can't be static" --target "$musl" -o "$work/x" "$here/window.slop"
    refuses "TLS needs OpenSSL, which a kit has only where it was given it" "isn't in the kit for $musl: it takes \`<openssl/" --target "$musl" -o "$work/x" "$here/secure.slop"
else
    no_target_kit "a musl build"
fi
if [ "$musl" = aarch64-linux-musl ]; then
    if target_kit x86_64-linux-musl; then
        "$sloppy" build --target x86_64-linux-musl -o "$work/x64" tests/run/comptime_params.slop 2>"$work/err" || cat "$work/err"
        check "on ARM64, a debug build for x86-64 runs its evaluator here" says "$work/x64" "x86-64"
        "$sloppy" build --backend native --release --target x86_64-linux-musl -o "$work/release" "$here/tool.slop" 2>"$work/err" || cat "$work/err"
        check "a native release from ARM64" says "$work/release" "x86-64"
    else
        no_target_kit "x86-64 Linux"
    fi
fi
glibc=$(uname -m)-linux-gnu
if target_kit "$glibc"; then
    "$sloppy" build --release --target "$glibc" -o "$work/plain" "$here/plain.slop" 2>"$work/err" || cat "$work/err"
    is "a glibc build, without the C and the libraries that it does without" "hi" "$("$work/plain" 2>&1)"
else
    no_target_kit "a glibc build"
fi
if target_kit aarch64-linux-musl; then
    "$sloppy" build --release --target aarch64-linux-musl -o "$work/arm" "$here/tool.slop" 2>"$work/err" || cat "$work/err"
    check "ARM Linux" says "$work/arm" "ARM aarch64"
    "$sloppy" build --backend native --target aarch64-linux-musl -o "$work/arm_debug" tests/run/comptime_params.slop 2>"$work/err" || cat "$work/err"
    check "a native debug build for ARM Linux, which runs its evaluator here" says "$work/arm_debug" "ARM aarch64"
    refuses "a native release for ARM64" "can't write a release for ARM64" --backend native --release --target aarch64-linux-musl -o "$work/x" "$here/tool.slop"
else
    no_target_kit "ARM Linux"
fi
refuses "a sanitizer" "a sanitizer can't" --sanitize --target "$musl" -o "$work/x" "$here/tool.slop"
refuses "with --static" "static already" --static --target "$musl" -o "$work/x" "$here/tool.slop"

# A Mac, which no kit has a runtime for.
refuses "a Mac" "there's no kit for aarch64-macos" --target aarch64-macos -o "$work/x" "$here/tool.slop"

# The same cache, afterwards, and what's built for here is still for here.
"$sloppy" build --release -o "$work/native" "$here/tool.slop" 2>"$work/err" || cat "$work/err"
is "built for here again, nothing's mixed up" "hello 12 9 listened" "$("$work/native" 2>&1)"
finish_tests
