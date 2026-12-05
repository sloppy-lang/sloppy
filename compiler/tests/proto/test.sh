#!/usr/bin/env bash
# `import std/proto`: the tests in tests/proto/proto.slop under ASan and UBSan with leak checking, and then with --release, whose free lists ASan bypasses. Then
# fuzz.slop changes the files in tests/proto/cases a little at a time, under ASan, with a time limit, so a panic or a hang fails it. SLOPPY_PROTO_FUZZ says
# how many rounds, and a few hundred thousand is a longer run of a few minutes.
set -u
guard_seconds=600
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
work=$PWD/build/proto
rm -rf "$work"
mkdir -p "$work"
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$PWD/build/xdg}
export SLOPPY_CHECK_LEAKS=1

test_area="proto"

for flavour in sanitize release; do
    build/sloppy test "--$flavour" tests/proto/proto.slop >"$work/out" 2>&1
    code=$?
    if [ "$code" -eq 0 ] && grep -q ', 0 failed' "$work/out" && ! grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked ' "$work/out"; then
        pass "$flavour: $(tail -1 "$work/out")"
    else
        fail "$flavour: exit code $code"
        grep -v '^ok ' "$work/out" | cut -c1-400 | sed 's/^/  | /' | head -40
    fi
done

if ! build/sloppy build --sanitize -o "$work/fuzz" tests/proto/fuzz.slop >"$work/fuzz-build.out" 2>&1; then
    fail "the fuzzer builds"
    head -40 "$work/fuzz-build.out"
else
    timeout 300 "$work/fuzz" "${SLOPPY_PROTO_FUZZ:-20000}" "$RANDOM$RANDOM" >"$work/fuzz.out" 2>&1
    code=$?
    if [ "$code" -eq 0 ] && grep -q '^fuzzed ' "$work/fuzz.out" && ! grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked ' "$work/fuzz.out"; then
        pass "$(tail -1 "$work/fuzz.out")"
    else
        fail "the parser, fuzzed: exit code $code$([ "$code" -eq 124 ] && echo ", which is the time limit")"
        tail -30 "$work/fuzz.out" | cut -c1-400
    fi
fi

build/sloppy emit-c tests/image/plain.slop >"$work/plain.c" 2>"$work/err"
check "a program that doesn't import it has none of it" [ -s "$work/plain.c" ] && check "not even a name" sh -c "! grep -qi 'proto3\|WRAPPERS_PROTO' '$work/plain.c'"

rm -rf "$work"
finish_tests
