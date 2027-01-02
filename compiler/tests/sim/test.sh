#!/usr/bin/env bash
# `sim test "name" { }`: a test that's run once a seed, on a clock that only its own waiting moves, with its tasks in an order the seed picks. What's checked is that an hour's
# wait takes no time, that both orders of two tasks turn up, that a test wrong for one order fails and says which seed, that the seed alone fails the same way again, that
# the same seeds give the same runs, that a test nothing can wake stops and says why, and so does one that starts another process. And its network: lines over a socket
# between two tasks, and an HTTP server with its clients, where every request gets its answer however the bytes were cut up. Under ASan and UBSan too, as a seed switches stacks
# in an order no ordinary test does. A health route's checks, and gRPC's health service's, run once for callers at once. Also a client that a scope's `onEnd` closes, whose tasks sleep until then, and a fixture whose scope ends as soon as its
# last task does. And C that waits by sloppy.h's functions, on the test's clock, and not on a socket of its own.
set -u
guard_seconds=300
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
work=$PWD/build/sim_test
rm -rf "$work"
mkdir -p "$work"
unset SLOPPY_SIM_SEED SLOPPY_SIM_SEEDS
test_area="sim"

started=$(date +%s%3N)
build/sloppy test --sanitize --seeds 300 tests/sim/time.slop >"$work/time.out" 2>"$work/time.err"
code=$?
took=$(($(date +%s%3N) - started))
is "tests of time and order pass" 0 "$code"
is "and all three of them" "3 passed, 0 failed" "$(tail -1 "$work/time.out")"
is "with nothing for a sanitizer to say" "" "$(cat "$work/time.err")"
# 300 seeds sleep for 5 hours and wait out 300 more between them. The limit is for building it under a sanitizer on a busy machine.
if [ "$took" -lt 60000 ]; then pass "300 hours of waiting take no time"; else fail "300 seeds took $took ms"; fi
is "each seed starts the clock at the start of 2000" 300 "$(grep -c '^2000-01-01T00:00:00Z$' "$work/time.out")"
is "and a minute of sleeping is a minute later" 300 "$(grep -c '^2000-01-01T00:01:00Z$' "$work/time.out")"
is "a limit of an hour ran out each time" 300 "$(grep -c '^timed out$' "$work/time.out")"
ab=$(grep -c '^ab$' "$work/time.out")
ba=$(grep -c '^ba$' "$work/time.out")
if [ "$ab" -gt 30 ] && [ "$ba" -gt 30 ] && [ $((ab + ba)) -eq 300 ]; then pass "two tasks run in both orders"; else fail "of 300 seeds, $ab were ab and $ba were ba"; fi
build/sloppy test --seeds 300 tests/sim/time.slop >"$work/again.out" 2>&1
is "the same seeds are the same runs" "$(grep -E '^(ab|ba)$' "$work/time.out" | tr -d '\n')" "$(grep -E '^(ab|ba)$' "$work/again.out" | tr -d '\n')"
is "a count of one is one run each" 1 "$(build/sloppy test --seeds 1 tests/sim/time.slop 2>&1 | grep -c -E '^(ab|ba)$')"

build/sloppy test tests/sim/order.slop >"$work/order.out" 2>&1
is "a test that's wrong for one order fails" 1 $?
seed=$(sed -n 's/^a simulated test failed with seed \([0-9]*\): `sloppy test --seed \1` runs only that one$/\1/p' "$work/order.out")
if [ -n "$seed" ]; then pass "and says which seed"; else fail "no seed in: $(cat "$work/order.out")"; fi
check "and what it found" grep -q 'left:  Some("second")' "$work/order.out"
check "and the test after it still ran" grep -q '^ok      an ordinary one after it still runs$' "$work/order.out"
is "that seed alone fails the same way" "$(grep -v '^ok ' "$work/order.out")" "$(build/sloppy test --seed "${seed:-0}" tests/sim/order.slop 2>&1 | grep -v '^ok ')"
# Which seeds pass is the seed's to say, so this looks for one.
passing=""
for candidate in 1 2 3 4 5 6 7 8 9 10 11 12; do
    if build/sloppy test --seed "$candidate" tests/sim/order.slop >/dev/null 2>&1; then
        passing=$candidate
        break
    fi
done
if [ -n "$passing" ]; then pass "and another seed passes"; else fail "none of the first twelve seeds passed"; fi
check "a report for a machine has the seed in it" grep -q 'failed with seed' <(build/sloppy test --machine tests/sim/order.slop 2>&1)

said=$(build/sloppy test tests/sim/stuck.slop 2>&1)
is "a test nothing can wake stops" 101 $?
is "and says so, with its seed" "sloppy: deadlock in a simulated test, with seed 1: every task is waiting, and nothing can wake them" "$said"

# What's sent to another core is waited for, and isn't a deadlock, but once it's back nothing else is coming.
build/sloppy test --sanitize tests/sim/cores.slop >"$work/cores.out" 2>"$work/cores.err"
is "s.parallel and parallelMap in a simulated test pass" "2 passed, 0 failed" "$(tail -1 "$work/cores.out")"
is "with nothing for a sanitizer to say" "" "$(cat "$work/cores.err")"
is "and another core's work took none of the test's time, on each seed" 100 "$(grep -c '^waited slept$' "$work/cores.out")"
is "and parallelMap did its work, on each seed" 100 "$(grep -c '^mapped 4$' "$work/cores.out")"
said=$(build/sloppy test tests/sim/stuck_cores.slop 2>&1)
is "a test nothing can wake once another core's done stops" 101 $?
is "and says so, where it waits after it" "back
sloppy: deadlock in a simulated test, with seed 1: every task is waiting, and nothing can wake them" "$said"

# Its network: sockets between tasks of the one process, which the system holds and the seed cuts up.
build/sloppy test --sanitize tests/sim/echo.slop >"$work/echo.out" 2>"$work/echo.err"
is "lines over a socket of its own pass" 0 $?
is "all three tests of it" "3 passed, 0 failed" "$(tail -1 "$work/echo.out")"
is "with nothing for a sanitizer to say" "" "$(cat "$work/echo.err")"
is "each seed's lines came back, long ones too" 100 "$(grep -c '^asked$' "$work/echo.out")"
is "a port nobody listens on refuses" 100 "$(grep -c "^can't connect to 127.0.0.1:9: Connection refused$" "$work/echo.out")"
is "a read nothing answers runs out of time" 100 "$(grep -c '^timed out$' "$work/echo.out")"

# A connection split in two, with a task reading one half while two write the other, in whichever order the seed runs them.
build/sloppy test --sanitize tests/sim/halves.slop >"$work/halves.out" 2>"$work/halves.err"
is "a split connection's reader and writers pass" 0 $?
is "all five tests of it" "5 passed, 0 failed" "$(tail -1 "$work/halves.out")"
is "with nothing for a sanitizer to say" "" "$(cat "$work/halves.err")"
is "each writer's lines came back whole and in its order, on each seed" 100 "$(grep -c '^heard 20 and 20$' "$work/halves.out")"
is "closing both halves stopped the read, whichever task went first" 100 "$(grep -c '^this half of the connection is closed$' "$work/halves.out")"

started=$(date +%s%3N)
build/sloppy test --sanitize tests/sim/http.slop >"$work/http.out" 2>"$work/http.err"
code=$?
took=$(($(date +%s%3N) - started))
is "a server and its clients in one test pass" 0 "$code"
is "all three tests of it" "3 passed, 0 failed" "$(tail -1 "$work/http.out")"
is "with nothing for a sanitizer to say" "" "$(cat "$work/http.err")"
is "every request got its one answer, on each seed" 100 "$(grep -c '^/big 200 200000, /big 200 200000, /hi 200 6, /hi 200 6, /nowhere 404 74, /slow 200 8$' "$work/http.out")"
is "a client gave up on a slow server each time" 100 "$(grep -c '^gave up$' "$work/http.out")"
is "a file went whole each way, with each send cut short where the seed said" 100 "$(grep -c '^served 329990 true, uploaded 329983 true$' "$work/http.out")"
# Each seed waits out 5 seconds of handler, 2 of a client's patience and a server's drain. The limit is for building it under a sanitizer on a busy machine.
if [ "$took" -lt 90000 ]; then pass "and none of that waiting was real"; else fail "100 seeds took $took ms"; fi
# The order the answers came in is the seed's, so it differs between seeds and not between runs.
build/sloppy test --seeds 100 tests/sim/http.slop >"$work/http_again.out" 2>&1
check "the same seeds are the same runs over sockets too" cmp -s "$work/http.out" "$work/http_again.out"
orders=$(grep '^in the order they came' "$work/http.out" | sort -u | wc -l)
if [ "$orders" -gt 10 ]; then pass "and the answers came in many orders"; else fail "100 seeds gave only $orders orders of answers"; fi

build/sloppy test --sanitize --seeds 20 tests/sim/files.slop >"$work/files.out" 2>"$work/files.err"
is "a copy a step at a time, alongside another task, passes" "1 passed, 0 failed" "$(tail -1 "$work/files.out")"
is "with nothing for a sanitizer to say" "" "$(cat "$work/files.err")"

build/sloppy test --sanitize tests/sim/on_end.slop >"$work/on_end.out" 2>"$work/on_end.err"
is "a client closed by its scope's onEnd, with tasks that sleep, passes on each seed" "1 passed, 0 failed" "$(tail -1 "$work/on_end.out")"
is "with nothing for a sanitizer to say" "" "$(cat "$work/on_end.err")"

build/sloppy test --sanitize tests/sim/fixture_end.slop >"$work/fixture_end.out" 2>"$work/fixture_end.err"
is "fixtures that end in a scope pass on each seed" "2 passed, 0 failed" "$(tail -1 "$work/fixture_end.out")"
is "and a scope ends as its last task does, taking no time" 100 "$(grep -c '^the fixture took 0s$' "$work/fixture_end.out")"
is "and a task that ends just as the limit does isn't cancelled, whichever runs first" 100 "$(grep -c '^the exact one took 8s$' "$work/fixture_end.out")"
is "with nothing for a sanitizer to say" "" "$(cat "$work/fixture_end.err")"

# A health route's checks, asked by many at once in whichever order the seed picks: one run between them, a caller that leaves while it waits, one that runs out
# of time while it runs them and finishes them for the rest, so one whose time is shorter than the check still runs it once a second, a failure and a panic for
# everyone who waited and given again like a pass, so a check that fails runs no more often, and `reuse` running out to the millisecond.
build/sloppy test --sanitize tests/sim/health.slop >"$work/health.out" 2>"$work/health.err"
is "a health route's checks shared between callers pass on each seed" "9 passed, 0 failed" "$(tail -1 "$work/health.out")"
is "a hundred at once ran it once, on each seed" 100 "$(grep -c '^200 x100, other x0, ran 1$' "$work/health.out")"
is "and two hundred asking for 5 s while it fails ran it 5 times, on each seed" 100 "$(grep -c '^10000 answered 503, 0 otherwise, ran 5$' "$work/health.out")"
is "and a caller whose time is shorter than the check, for 3 s, ran it 3 times, on each seed" 100 "$(grep -c ' calls, 0 out of time, ran 3$' "$work/health.out")"
is "with nothing for a sanitizer to say" "" "$(grep -E 'AddressSanitizer|LeakSanitizer|runtime error' "$work/health.err")"

# gRPC's health service the same way, over a network of the test's own: Checks at once, a failure, a caller whose deadline passes while it runs the checks,
# twenty watchers that start apart, and a caller whose deadline is shorter than the checks.
build/sloppy test --sanitize tests/sim/grpc_health.slop >"$work/grpc_health.out" 2>"$work/grpc_health.err"
is "gRPC's health service shares its runs on each seed" "6 passed, 0 failed" "$(tail -1 "$work/grpc_health.out")"
is "a hundred Checks at once ran the checks once, on each seed" 100 "$(grep -c '^1 x100, ran 1$' "$work/grpc_health.out")"
is "and twenty watchers for 11 s ran them 11 times, on each seed" 100 "$(grep -c '^20 heard, ran 11$' "$work/grpc_health.out")"
is "and a caller whose deadline is 2 ms, against a check of 5 ms, for 2.5 s ran them 3 times, on each seed" 100 "$(grep -c '^125 calls, ran 3$' "$work/grpc_health.out")"
is "with nothing for a sanitizer to say" "" "$(grep -E 'AddressSanitizer|LeakSanitizer|runtime error' "$work/grpc_health.err")"

build/sloppy test --sanitize tests/sim/c_waits.slop >"$work/c_waits.out" 2>"$work/c_waits.err"
is "C that waits for hours does so on the test's clock, on each seed" "1 passed, 0 failed 100" "$(tail -1 "$work/c_waits.out") $(grep -c '^waited for hours$' "$work/c_waits.out")"
is "with nothing for a sanitizer to say" "" "$(cat "$work/c_waits.err")"
said=$(build/sloppy test tests/sim/c_waits_outside.slop 2>&1)
is "C that waits on a socket of its own stops" 101 $?
is "and what to do about it is said" "sloppy: a simulated test can only wait on a socket of its own, and not on a pipe, another process or a descriptor it was handed: make it a \`test\` without \`sim\`" "$said"

if said=$(build/sloppy test tests/sim/process.slop 2>&1); then fail "another process in a simulated test went ahead"; else pass "another process in a simulated test is refused"; fi
case $said in
*"make it a \`test\` without \`sim\`"*) pass "and what to do about it is said" ;;
*) fail "it said: $said" ;;
esac
finish_tests
