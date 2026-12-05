#!/usr/bin/env bash
# `sloppy build --target`: what it makes, what it refuses, and that it stays out of what's built for this machine. A program built for here can be run, and the rest are only looked at.
set -u
guard_seconds=280
. "$(dirname "$0")/../guard.sh"
test_area=cross
compiler=$(cd "$(dirname "$0")/../.." && pwd)
sloppy=$compiler/build/sloppy
here=$compiler/tests/cross
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
# Sloppy's cache starts empty, but zig's is shared: a `zig` that's a version manager keeps the toolchain it downloads there, and an empty one fetched it again each run.
zig_cache=${XDG_CACHE_HOME:-$HOME/.cache}/zig
mkdir -p "$zig_cache" "$work/cache"
ln -s "$zig_cache" "$work/cache/zig"
export XDG_CACHE_HOME=$work/cache

if ! command -v zig >/dev/null; then skip_all "there's no zig to build with"; fi

says() { file "$1" 2>/dev/null | grep -q "$2"; }

"$sloppy" build --release --target x86_64-linux-musl -o "$work/here" "$here/tool.slop" 2>"$work/err" || cat "$work/err"
check "a musl build is static" says "$work/here" "statically linked\|static-pie"
is "and it runs" "hello 12 9 listened" "$("$work/here" 2>&1)"

"$sloppy" build --release --target aarch64-linux-musl -o "$work/arm" "$here/tool.slop" 2>"$work/err" || cat "$work/err"
check "ARM Linux" says "$work/arm" "ARM aarch64"
"$sloppy" build --release --target aarch64-macos -o "$work/mac" "$here/tool.slop" 2>"$work/err" || cat "$work/err"
check "Apple Silicon" says "$work/mac" "Mach-O 64-bit arm64"
if command -v llvm-objdump >/dev/null; then
    check "signed, as Apple Silicon won't run it otherwise" bash -c "llvm-objdump --macho --private-headers '$work/mac' | grep -q LC_CODE_SIGNATURE"
else
    skip "whether it's signed: there's no llvm-objdump"
fi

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
refuses "a window needs this machine's SDL" "only this machine's" --target aarch64-macos -o "$work/x" "$here/window.slop"
refuses "TLS needs this machine's OpenSSL" "only this machine's" --target aarch64-macos -o "$work/x" "$here/secure.slop"
refuses "an Intel Mac, which has no context switch yet" "context switch" --target x86_64-macos -o "$work/x" "$here/tool.slop"
refuses "a sanitizer" "a sanitizer can't" --sanitize --target aarch64-macos -o "$work/x" "$here/tool.slop"
refuses "with --static" "static already" --static --target x86_64-linux-musl -o "$work/x" "$here/tool.slop"

# The same cache, afterwards, and what's built for here is still for here.
"$sloppy" build --release -o "$work/native" "$here/tool.slop" 2>"$work/err" || cat "$work/err"
is "built for here again, nothing's mixed up" "hello 12 9 listened" "$("$work/native" 2>&1)"
finish_tests
