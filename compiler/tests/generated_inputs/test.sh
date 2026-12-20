#!/usr/bin/env bash
# `any<T>()` in a `sim test`, as seen from outside: a failing property says its seed before anything else, what it made, and the smallest value that
# still fails in the same place, which a shrink that fails somewhere else, or after a `try`, doesn't change. `--seed` makes the same shrunk failure
# again, a report for a machine has it, and so do shared-out runs. Each value that's tried while shrinking runs in a process of its own, so one that
# crashes, deadlocks or never ends isn't the end of the test or of the ones after it, and shrinking stops in time for a test's timeout and the whole
# run's. Under ASan and UBSan too. What it can't do is said: a plain test that reaches it through a helper, and a rule nothing it makes keeps. What
# should hold of the standard library for every value holds on 2,000 seeds. And a program that doesn't call it has none of its C.
set -u
guard_seconds=300
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
work=$PWD/build/generated_inputs_test
rm -rf "$work"
mkdir -p "$work"
unset SLOPPY_SIM_SEED SLOPPY_SIM_SEEDS
test_area="generated inputs"
here=tests/generated_inputs

build/sloppy test --sanitize $here/shrink.slop >"$work/shrink.out" 2>"$work/shrink.err"
is "a property that's wrong for some values fails" 1 $?
check "and says what it made first" grep -q '^  case:  line = Line { sku: ".*", quantity: [0-9]*' "$work/shrink.err"
seed=$(sed -n 's/^a simulated test failed with seed \([0-9]*\), and what it made is being shrunk$/\1/p' "$work/shrink.err")
if [ -n "$seed" ]; then pass "and its seed, before shrinking starts"; else fail "no seed before shrinking in: $(cat "$work/shrink.err")"; fi
check "then how far it shrank, within what bounds" grep -qE '^shrunk in [0-9]+ steps?, from [0-9]+ choices to [0-9]+, in [0-9]+ runs? of at most 1000 in 30 seconds; the smallest that still fails:$' "$work/shrink.err"
check "then the smallest, by the name it was bound to: one line, at exactly 1000" grep -qx '  lines = \[Line { sku: "", quantity: 1000 }\]' "$work/shrink.err"
check "and that one's own failure" grep -qx '  left:  1000' "$work/shrink.err"
is "and last, the seed again, to run it on its own" "a simulated test failed with seed ${seed:-x}: \`sloppy test --seed ${seed:-x}\` runs only that one" "$(tail -1 "$work/shrink.err")"
check "with nothing for a sanitizer to say" bash -c "! grep -qE 'Sanitizer|runtime error' '$work/shrink.err'"
check "and the test after it still ran" grep -q '^ok      an ordinary one after it still runs$' "$work/shrink.out"
build/sloppy test --seed "${seed:-0}" $here/shrink.slop >"$work/again.out" 2>"$work/again.err"
is "that seed alone fails the same way, shrunk to the same" "$(cat "$work/shrink.err")" "$(cat "$work/again.err")"
build/sloppy test $here/shrink.slop >/dev/null 2>"$work/third.err"
is "and so does the whole run again" "$(cat "$work/shrink.err")" "$(cat "$work/third.err")"
build/sloppy test --machine $here/shrink.slop >"$work/machine.out" 2>&1
line=$(grep '^test	fail	no line has a big quantity	' "$work/machine.out")
if [[ $line == *'\n  lines = [Line { sku: "", quantity: 1000 }]\n'*"failed with seed ${seed:-x}:"* ]]; then pass "a report for a machine has the shrunk value and the seed"; else fail "a report for a machine said: $(cat "$work/machine.out")"; fi
build/sloppy test --jobs 2 $here/shrink.slop >"$work/jobs.out" 2>&1
is "and so does a run shared out over two programs" 1 "$(grep -c '^  lines = \[Line { sku: "", quantity: 1000 }\]$' "$work/jobs.out")"

build/sloppy test --sanitize $here/elsewhere.slop >"$work/elsewhere.out" 2>&1
is "a property wrong in two places fails" 1 $?
check "and is shrunk to what fails in the first place" grep -qx '  xs = \[0, 0, 0, 0\]' "$work/elsewhere.out"
is "never to what fails in the other, which is simpler" 0 "$(grep -c 'elsewhere.slop:8' "$work/elsewhere.out")"
check "with nothing for a sanitizer to say" bash -c "! grep -qE 'Sanitizer|runtime error' '$work/elsewhere.out'"

build/sloppy test $here/places.slop >"$work/places.out" 2>&1
is "a property that fails at a try fails" 1 $?
check "and is shrunk to what fails at the try" grep -qx '  xs = \[0, 0, 0, 0\]' "$work/places.out"
is "and never to the assert after it" 0 "$(grep -c 'places.slop:13' "$work/places.out")"

build/sloppy test --sanitize $here/apart.slop >"$work/apart.out" 2>&1
is "shrinks that crash, deadlock or never end don't end the run" "1 passed, 3 failed" "$(tail -1 "$work/apart.out")"
is "and each of those tests fails with its seed" 3 "$(grep -c '^a simulated test failed with seed [0-9]*: `sloppy test --seed [0-9]*` runs only that one$' "$work/apart.out")"
is "and its smallest value, as it was made and as its assert shows it" 6 "$(grep -c '^  xs = \[0, 0, 0, 0\]$' "$work/apart.out")"
check "with nothing for a sanitizer to say" bash -c "! grep -qE 'Sanitizer|runtime error' '$work/apart.out'"

# Each run of these waits on the real clock, so shrinking can't finish in the time there is however fast the machine is. Whether it got as far as
# starting is the machine's to say, so either is right: what has to hold is that each fails as itself, with its seed, and nothing is stopped.
build/sloppy test --timeout 8 $here/timeouts.slop >"$work/timeouts.out" 2>&1
is "slow tests that shrink past their time fail as themselves" "0 passed, 2 failed" "$(tail -1 "$work/timeouts.out")"
is "and say their seeds" 2 "$(grep -c '^a simulated test failed with seed [0-9]*: `sloppy test --seed [0-9]*` runs only that one$' "$work/timeouts.out")"
is "having stopped shrinking for their time, or not started it" 2 "$(grep -cE "before its time ran out, so another run may stop elsewhere|^there isn't time left, within the test's timeout or the whole run's, to shrink what it made$" "$work/timeouts.out")"
is "and none ran out of time instead" 0 "$(grep -c 'took longer than its timeout' "$work/timeouts.out")"
is "nor did the whole run" 0 "$(grep -c "didn't finish in 8 seconds" "$work/timeouts.out")"

build/sloppy test $here/refusals.slop >"$work/refusals.out" 2>&1
is "what any can't do fails the tests that ask" "0 passed, 2 failed" "$(tail -1 "$work/refusals.out")"
check "a plain test that reaches it through a helper is told to be a sim test, at the helper's call" grep -q '^tests/generated_inputs/refusals.slop:8: panic: `any` only makes values in a `sim test`, whose seed picks them: make the test that called it a `sim test`$' "$work/refusals.out"
check "a rule nothing it makes keeps is named, with the rule, at the test's call" grep -q '^tests/generated_inputs/refusals.slop:16: panic: `any` couldn'"'"'t make a `Rare` that keeps its rule, `self % 1000003 == 17`, in 100 tries: give it a `test fn Rare.any(c: test.Choices): Rare` that makes one$' "$work/refusals.out"
is "and that isn't shrunk, as the test never got to run" 0 "$(grep -c '^shrunk in' "$work/refusals.out")"

build/sloppy test --seeds 2000 $here/stdlib.slop >"$work/stdlib.out" 2>&1
is "what should hold of the standard library for every value holds on 2,000 seeds" "8 passed, 0 failed" "$(tail -1 "$work/stdlib.out")"

# What's made for a program that calls it, and none of it for one that doesn't, by what each test program links, which is the same whichever
# backend built it: the default, and the C path.
for backend in default c; do
    with=$(built_test_program build/sloppy $backend $here/shrink.slop "$work/symbols-$backend")
    without=$(built_test_program build/sloppy $backend $here/plain.slop "$work/symbols-$backend")
    check "a sim test that calls it runs its seeds through what shrinks ($backend)" sh -c "nm --defined-only '$with' | grep -q ' T sl_any_test\$'"
    check "one that doesn't, through sl_sim_test as before ($backend)" sh -c "nm --defined-only '$without' | grep -q ' T sl_sim_test\$'"
    # Only what's defined: a strict test runner refers to what `any` needs weakly, which nm lists too.
    is "with none of what any needs ($backend)" 0 "$( [ -n "$without" ] && nm --defined-only "$without" | grep -c ' sl_any')"
done
finish_tests
