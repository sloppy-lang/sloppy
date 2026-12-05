#!/usr/bin/env bash
# `sloppy test --repeat N`, from outside: how often each test failed, the output of one run, a crash or a timeout as one failed run, fresh fixtures for each
# run and one of the whole run for all of them, and the totals with flaky tests counted apart, alone, over --jobs, for an editor, in a report and in a project.
guard_seconds=180
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.." || exit 1
test_area="repeat"
ulimit -c 0
sloppy=$PWD/build/sloppy
work=$PWD/build/repeat_run
rm -rf "$work"
mkdir -p "$work/runs"
# Where each test counts its runs, as each run is a process of its own.
export RUNS_DIR=$work/runs

cat >"$work/runs.slop" <<'SLOP'
import std/env
import std/fs

extern "stdlib.h" {
  fn abort()
}

// Which run of `name` this is, from 1.
fn runNumber(name: string): int {
  let path = "${env.get("RUNS_DIR") ?? "."}/${name}"
  let _ = fs.append(path, "x")
  return (fs.readText(path) ?? "").length
}

fixture fresh(): int {
  provide runNumber("fresh")
}

test "steady" {
  print("steady says hi")
  assert 1 + 1 == 2
}

test "flaky" {
  let n = runNumber("flaky")
  print("flaky run ${n}")
  assert n % 2 == 1
}

test "broken" {
  let n = runNumber("broken")
  print("broken run ${n}")
  assert n == 0
}

test "crashes" {
  if runNumber("crashes") == 2 {
    abort()
  }
}

test "hangs" (timeout: "1s") {
  if runNumber("hangs") == 3 {
    sleep(Duration.seconds(30))
  }
}

test "fixtures" {
  let made = try use(fresh)
  assert made == runNumber("fixtures")
}

fn main() {}
SLOP

run() { # what's left of the counts is taken away first
    rm -rf "$RUNS_DIR"
    mkdir -p "$RUNS_DIR"
    "$sloppy" test "$@" >"$work/out" 2>&1
}
has() { grep -qxF -- "$1" "$work/out"; }
count() { grep -cF -- "$1" "$work/out"; }

run --repeat 4 "$work/runs.slop"
is "a test that fails some of its runs fails the run" 1 "$?"
check "one that passes every time has its line once, with the count" has "ok      steady (4 runs)"
is "and what it printed once" 1 "$(count "steady says hi")"
check "one that fails some of the time is flaky, with how many of its runs failed" has "FLAKY   flaky (2 of 4 runs failed)"
check "with what its first failing run printed" has "flaky run 2"
check "and said" grep -q "runs.slop:[0-9]*: assertion failed: n % 2 == 1" "$work/out"
is "and only that run's" 0 "$(count "flaky run 4")"
check "one that fails every time has failed" has "FAILED  broken (4 of 4 runs failed)"
is "with what its first run printed, and no other's" "1 0" "$(count "broken run 1") $(count "broken run 2")"
check "a run that crashes is one failed run" has "FLAKY   crashes (1 of 4 runs failed)"
check "and says what ended it" grep -q "this run was ended by signal 6" "$work/out"
check "a run that times out is one failed run" has "FLAKY   hangs (1 of 4 runs failed)"
check "and says so" grep -q "this test took longer than its timeout of 1s" "$work/out"
check "each run gets a fixture of its own" has "ok      fixtures (4 runs)"
is "made once for each run" 4 "$(wc -c <"$RUNS_DIR/fresh")"
check "the totals count tests, with the flaky ones apart" has "2 passed, 1 failed, 3 flaky"

run --repeat 3 --only steady "$work/runs.slop"
is "with nothing flaky it passes" 0 "$?"
check "and says there were none" has "1 passed, 0 failed, 0 flaky"
run --only steady "$work/runs.slop"
check "without it, a test runs once and is said as before" sh -c "grep -qx 'ok      steady' '$work/out' && grep -qx '1 passed, 0 failed' '$work/out'"

run --repeat 4 --jobs 3 "$work/runs.slop"
is "over --jobs: it fails" 1 "$?"
check "with one total" sh -c "[ \$(grep -c 'passed,' '$work/out') = 1 ] && grep -qx '2 passed, 1 failed, 3 flaky' '$work/out'"
is "and each test once" "1 1 1" "$(count "FLAKY   flaky") $(count "FAILED  broken") $(count "ok      fixtures")"

run --repeat 4 --machine "$work/runs.slop"
is "for an editor: it fails" 1 "$?"
check "a flaky test is \`flaky\`, with how many of its runs failed before what it said" grep -q "^test	flaky	flaky	[0-9]*	failed 2 of 4 runs\\\\nflaky run 2\\\\n" "$work/out"
check "one that failed every time is \`fail\`" grep -q "^test	fail	broken	[0-9]*	failed 4 of 4 runs" "$work/out"
check "and the summary counts the flaky ones last" has "summary	2	1	1	0	3"

run --repeat 3 --only flaky --report console --report "junit:$work/junit.xml" "$work/runs.slop"
is "with reports: it fails" 1 "$?"
check "the console says it's flaky" grep -q "^FLAKY   flaky" "$work/out"
check "and counts it" has "0 passed, 0 failed, 1 flaky"
check "JUnit has it as a failure, saying how many runs failed" grep -q '<failure message="failed 1 of 3 runs">' "$work/junit.xml"

# A skip says a test didn't run, so it doesn't hide a run before it that failed.
cat >"$work/skips.slop" <<'SLOP'
import std/env
import std/fs

fn runNumber(name: string): int {
  let path = "${env.get("RUNS_DIR") ?? "."}/${name}"
  let _ = fs.append(path, "x")
  return (fs.readText(path) ?? "").length
}

test "fails, then skips" {
  if runNumber("then skips") == 2 {
    skip "not here"
  }
  assert false
}

test "skips" {
  skip "never here"
}

fn main() {}
SLOP
run --repeat 3 "$work/skips.slop"
is "a test that failed and then skipped fails the run" 1 "$?"
check "it's flaky, counting the run that skipped" has "FLAKY   fails, then skips (1 of 2 runs failed)"
check "one that only skips is skipped" has "SKIP    skips: never here"
run --repeat 3 --machine "$work/skips.slop"
check "for an editor it's flaky too, and not skipped" grep -q "^test	flaky	fails, then skips	" "$work/out"

# A scenario tagged @skip never runs, so it mustn't be said with the runs of the one before it.
mkdir -p "$work/scenarios"
cat >"$work/scenarios/steps.slop" <<'SLOP'
import std/env
import std/fs
import std/gherkin

fn runNumber(name: string): int {
  let path = "${env.get("RUNS_DIR") ?? "."}/${name}"
  let _ = fs.append(path, "x")
  return (fs.readText(path) ?? "").length
}

step "it fails every other time" {
  assert runNumber("scenario") % 2 == 1
}
SLOP
cat >"$work/scenarios/things.feature" <<'EOF'
Feature: Things

  Scenario: first
    Then it fails every other time

  @skip
  Scenario: second skipped
    Then it fails every other time
EOF
run --repeat 4 --no-skips "$work/scenarios"
check "a flaky scenario is flaky" has "FLAKY   Things: first (2 of 4 runs failed)"
check "and the skipped one after it, with --no-skips, failed without running" has "FAILED  Things: second skipped"
check "the totals" has "0 passed, 1 failed, 1 flaky"

# Each run is checked for leaks, as a whole run is at its end: what's still alive with SLOPPY_CHECK_LEAKS, and what LeakSanitizer finds under --sanitize. A cycle
# that nothing collects is the first, and memory C drops the second.
mkdir -p "$work/leaks"
cat >"$work/leaks/drops.h" <<'EOF'
#include <stdlib.h>
static void drop_some(void) {
    void *volatile kept = malloc(64);
    kept = NULL;
}
EOF
cat >"$work/leaks/leaks.slop" <<'SLOP'
import std/env
import std/fs

extern "drops.h" {
  fn drop_some()
}

mutable type Node = {
  var next: Node?,
}

fn runNumber(name: string): int {
  let path = "${env.get("RUNS_DIR") ?? "."}/${name}"
  let _ = fs.append(path, "x")
  return (fs.readText(path) ?? "").length
}

test "leaks a cycle now and then" {
  if runNumber("cycle") == 2 {
    let n = Node { next: None }
    n.next = n
  }
}

test "drops memory now and then" {
  if runNumber("drops") == 2 {
    drop_some()
  }
}

test "keeps nothing" {
  assert ["a", "b"].map(s => s.upper()).length == 2
}

fn main() {}
SLOP
SLOPPY_CHECK_LEAKS=1 run --repeat 3 --only "keeps nothing" "$work/leaks"
is "what keeps nothing passes with SLOPPY_CHECK_LEAKS" 0 "$?"
SLOPPY_CHECK_LEAKS=1 run --repeat 3 --only cycle "$work/leaks"
is "a run with something still alive at its end fails" 1 "$?"
check "so a test that leaks once is flaky" has "FLAKY   leaks a cycle now and then (1 of 3 runs failed)"
check "and what leaked is said" grep -q "leaked 1 objects" "$work/out"
run --repeat 3 --sanitize --only drops "$work/leaks"
is "under --sanitize, a run that LeakSanitizer finds a leak in fails" 1 "$?"
check "so a test that drops memory once is flaky" has "FLAKY   drops memory now and then (1 of 3 runs failed)"
check "and LeakSanitizer said what" grep -q "LeakSanitizer: detected memory leaks" "$work/out"
run --repeat 3 --sanitize --only "keeps nothing" "$work/leaks"
is "and finds nothing in one that keeps nothing" 0 "$?"

# A `sim test` repeats all its seeds, and a failure still names its seed.
cat >"$work/sim.slop" <<'SLOP'
import std/env
import std/fs

fn runNumber(name: string): int {
  let path = "${env.get("RUNS_DIR") ?? "."}/${name}"
  let _ = fs.append(path, "x")
  return (fs.readText(path) ?? "").length
}

sim test "seeded" {
  assert runNumber("seeded") != 5
}

fn main() {}
SLOP
run --repeat 3 --seeds 3 "$work/sim.slop"
is "a sim test that fails one time through its seeds: it fails" 1 "$?"
check "it's flaky" has "FLAKY   seeded (1 of 3 runs failed)"
check "and the seed is named" grep -q "a simulated test failed with seed [0-9]*: \`sloppy test --seed [0-9]*\` runs only that one" "$work/out"
is "each run went through the seeds, and the one that failed stopped at it" 8 "$(wc -c <"$RUNS_DIR/seeded")"

# A project's run, in layers: the counts go to its totals, and a fixture of the whole run is made once for all of its runs.
project=$work/project
mkdir -p "$project/src/app" "$project/tests/orders"
cat >"$project/sloppy.scoop" <<'EOF'
source: "src"
test: {
  layers: [
    .Layer { name: "unit", paths: ["src"] },
    .Layer { name: "integration", paths: ["tests"] },
  ],
}
EOF
cat >"$project/src/app/app.slop" <<'SLOP'
import std/env
import std/fs

pub fn runNumber(name: string): int {
  let path = "${env.get("RUNS_DIR") ?? "."}/${name}"
  let _ = fs.append(path, "x")
  return (fs.readText(path) ?? "").length
}

test "unit steady" {
  assert 2 * 2 == 4
}

test "unit flaky" {
  assert runNumber("unit") != 2
}
SLOP
cat >"$project/tests/orders/orders.slop" <<'SLOP'
import app

fixture server(lifetime: .Run): int {
  provide app.runNumber("server")
}

test "orders" {
  assert try use(server) == 1
}

test "orders again" {
  assert try use(server) == 1
}
SLOP
rm -rf "$RUNS_DIR"
mkdir -p "$RUNS_DIR"
(cd "$project" && "$sloppy" test --repeat 3) >"$work/out" 2>&1
is "a project: it fails" 1 "$?"
check "the layer says what's flaky" has "unit: 1 flaky (src/app)"
check "the totals count the flaky ones apart" has "3 passed, 0 failed, 1 flaky, in 2 packages"
is "a fixture of the whole run is made once for every run of every test" 1 "$(wc -c <"$RUNS_DIR/server")"
rm -rf "$RUNS_DIR"
mkdir -p "$RUNS_DIR"
(cd "$project" && "$sloppy" test --repeat 3 --machine --layer integration) >"$work/out" 2>&1
is "one layer of it, for an editor: it passes" 0 "$?"
check "with its summary" has "summary	2	0	1	0	0"
run --repeat 1 "$project/..."
check "every project under a directory, once each with --repeat 1: nothing's said of flaky ones" sh -c "grep -q '^=== 4 passed, 0 failed, in 1 project' '$work/out' && ! grep -q '[0-9] flaky' '$work/out'"
run --repeat 2 "$project/..."
check "and with --repeat 2, it is" grep -q "^=== 3 passed, 0 failed, 1 flaky, in 1 project" "$work/out"

rm -rf "$work"
finish_tests
