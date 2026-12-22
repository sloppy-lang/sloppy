#!/usr/bin/env bash
# `import std/proto`: the tests in tests/proto/proto.slop under ASan and UBSan with leak checking, and then with --release, whose free lists ASan bypasses. Then
# fuzz.slop changes the files in tests/proto/cases a little at a time, under ASan, with a limit on its time on a CPU, so a panic or a hang fails it.
# SLOPPY_PROTO_FUZZ says how many rounds, and a few hundred thousand is a longer run of a few minutes.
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
    # It's all on one thread and never waits for anything, so a hang is time on a CPU, and the limit is on that and not on the clock: 20000 rounds take
    # 30 s of it here, and on the Nightly's four busy cores the clock went past 300 s. SIGXCPU ends it at the limit. The script's own limit is the clock's.
    seed=$RANDOM$RANDOM
    (ulimit -S -t 300 && exec "$work/fuzz" "${SLOPPY_PROTO_FUZZ:-20000}" "$seed") >"$work/fuzz.out" 2>&1
    code=$?
    if [ "$code" -eq 0 ] && grep -q '^fuzzed ' "$work/fuzz.out" && ! grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked ' "$work/fuzz.out"; then
        pass "$(tail -1 "$work/fuzz.out")"
    else
        fail "the parser, fuzzed with seed $seed: exit code $code$([ "$code" -eq 152 ] && echo ", which is its limit of 300 s on a CPU")"
        tail -30 "$work/fuzz.out" | cut -c1-400
    fi
fi

carried build/sloppy tests/image/plain.slop "$work/plain.carries"
check "a program that doesn't import it has none of it" [ -s "$work/plain.carries" ] && check "not even a name" sh -c "! grep -qi 'proto3\|WRAPPERS_PROTO' '$work/plain.carries'"

rm -rf "$work"
finish_tests
