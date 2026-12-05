#!/usr/bin/env bash
# What tests/lib.sh says, from a script that uses it: printed text, exit codes, and the lines that reports are made from.
guard_seconds=60
. "$(dirname "$0")/guard.sh"
cd "$(dirname "$0")/.." || exit 1
sloppy=$PWD/build/sloppy
here=$PWD/tests
work=$PWD/build/lib_test
rm -rf "$work"
mkdir -p "$work"
test_area="lib"

write_script() { # its name, then its body
    { echo "#!/usr/bin/env bash"; echo "guard_seconds=30"; echo ". \"$here/guard.sh\""; echo "$2"; } >"$work/$1"
    chmod +x "$work/$1"
}

write_script mixed.sh 'test_area=thing
pass "a good one"
fail "a bad one: details
on another line"
check "a command that works" true
check "a command that does not" false
is "same" a a
is "different" a b
skip "a part: no tool here"
finish_tests'
out=$(SLOPPY_TEST_EVENTS=$work/mixed.events "$work/mixed.sh")
is "a failure exits with 1" 1 "$?"
check "ok lines say where from" grep -qx "ok thing: a good one" <<<"$out"
check "failure lines say where from" grep -qx "FAILED thing: a bad one: details" <<<"$out"
is "it's one event for each" 7 "$(wc -l <"$work/mixed.events")"
check "a pass" grep -qxF "$(printf 'test\tpass\ta good one\t0\t')" "$work/mixed.events"
check "a failure's name is its first line, and the rest is what it says" grep -qxF "$(printf 'test\tfail\ta bad one: details\t0\ta bad one: details\\non another line')" "$work/mixed.events"
check "an expected value" grep -qF 'different: expected `a`, got `b`' "$work/mixed.events"
check "a skip" grep -qxF "$(printf 'test\tskip\ta part: no tool here\t0\ta part: no tool here')" "$work/mixed.events"

write_script passes.sh 'pass "fine"
skip "not this"
finish_tests'
SLOPPY_TEST_EVENTS=$work/passes.events "$work/passes.sh" >/dev/null
is "a skip isn't a failure" 0 "$?"

write_script none.sh 'skip_all "none of it, here"
pass "not reached"'
out=$(SLOPPY_TEST_EVENTS=$work/none.events "$work/none.sh")
is "skipping everything is 77, through the guard" 77 "$?"
is "and it stops there" "SKIPPED none of it, here" "$out"

# Scripts run other scripts, some of them to watch them fail, which mustn't count as the outer one failing.
write_script inner.sh 'fail "on purpose"
finish_tests'
write_script outer.sh "\"$work/inner.sh\" >/dev/null; pass \"watched it fail\"; finish_tests"
SLOPPY_TEST_EVENTS=$work/outer.events "$work/outer.sh" >/dev/null
is "an outer script is fine when its inner one fails" 0 "$?"
is "and only says what it did itself" 1 "$(wc -l <"$work/outer.events")"

write_script fast.sh 'fail "one"
pass "not reached"'
out=$(PROCESSES_FAIL_FAST=1 "$work/fast.sh")
is "failing fast stops at the first" "FAILED one" "$out"

many=$(for _ in $(seq 256); do echo 'fail "again"'; done)
write_script many.sh "$many
finish_tests"
"$work/many.sh" >/dev/null
is "256 failures isn't exit code 0" 1 "$?"

# And into a report, skips and all.
{ printf 'package\tmixed\n'; cat "$work/mixed.events"; } >"$work/all.events"
"$sloppy" test --report "junit:$work/out/r.xml" --events "$work/all.events"
is "a report of failures exits with 1" 1 "$?"
check "the checks are tests" grep -q 'tests="7" failures="3" errors="0" skipped="1"' "$work/out/r.xml"
check "a skip is one in JUnit" grep -q '<skipped message="a part: no tool here">' "$work/out/r.xml"
{ printf 'package\tpasses\n'; cat "$work/passes.events"; } >"$work/fine.events"
"$sloppy" test --report "junit:$work/fine.xml" --events "$work/fine.events"
is "a report with only passes and skips exits with 0" 0 "$?"
"$sloppy" test --events "$work/all.events" >/dev/null 2>&1
is "--events with no report is a mistake" 2 "$?"

rm -rf "$work"
finish_tests
