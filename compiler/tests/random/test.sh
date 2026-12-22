#!/usr/bin/env bash
# `import std/random`: the tests in tests/random/random.slop under ASan and UBSan with leak checking, and then with --release, whose free lists ASan bypasses. Then that
# a `sim test` seeds it from its seed, so a seed alone gives what it gave in a run of many, that an `Rng` can't go to another task, and that a program that doesn't
# import it has none of it.
set -u
guard_seconds=300
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
work=$PWD/build/random
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$PWD/build/xdg}
export SLOPPY_CHECK_LEAKS=1
unset SLOPPY_SIM_SEED SLOPPY_SIM_SEEDS
rm -rf "$work"
mkdir -p "$work"

test_area="random"

for flavour in sanitize release; do
    build/sloppy test "--$flavour" tests/random/random.slop >"$work/out" 2>&1
    code=$?
    if [ "$code" -eq 0 ] && grep -q ', 0 failed' "$work/out" && ! grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked ' "$work/out"; then
        pass "$flavour: $(tail -1 "$work/out")"
    else
        fail "$flavour: exit code $code"
        grep -v '^ok ' "$work/out" | cut -c1-400 | sed 's/^/  | /' | head -40
    fi
done

build/sloppy test --seeds 3 tests/random/sim.slop >"$work/many" 2>&1
is "a sim test with random passes" 0 $?
is "a seed alone gives what it gave among many" "$(grep '^first ' "$work/many" | sed -n 3p)" "$(build/sloppy test --seed 3 tests/random/sim.slop 2>&1 | grep '^first ')"
is "whichever test ran before it" "$(grep '^second ' "$work/many" | sed -n 3p)" "$(build/sloppy test --seed 3 --only second tests/random/sim.slop 2>&1 | grep '^second ')"
is "and each seed gives its own" 3 "$(grep '^first ' "$work/many" | sort -u | wc -l)"

build/sloppy check tests/random/capture.slop >"$work/capture" 2>&1
is "an Rng can't go to another task" 1 $?
check "and the error says why" grep -q "captures \`rng\`, which can change" "$work/capture"

carried build/sloppy tests/image/plain.slop "$work/plain.carries"
check "a program that doesn't import it has none of it" [ -s "$work/plain.carries" ] && check "not even a name" sh -c "! grep -q 'sl_random\|xoshiro' '$work/plain.carries'"

rm -rf "$work"
if [ "$failures" -gt 0 ]; then
    echo "FAILED tests/random: $failures"
    exit 1
fi
echo "ok tests/random"
