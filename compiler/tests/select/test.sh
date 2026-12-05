#!/usr/bin/env bash
# `sloppy test --watch` running only the tests an edit could have changed, from outside: which tests each kind of edit runs again, what's always run, and what's run in full.
guard_seconds=400
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.." || exit 1
test_area="select"
ulimit -c 0
sloppy=$PWD/build/sloppy
work=$PWD/build/select_run
rm -rf "$work"
mkdir -p "$work/tmp"
# Its own, so that the records a watcher keeps can be looked at, and so that another script's watchers aren't in the way.
export TMPDIR=$work/tmp
export SELECT_LOG=$work/log

within() { # seconds, then a command to keep trying
    local deadline=$((SECONDS + $1))
    shift
    until "$@"; do
        [ "$SECONDS" -lt "$deadline" ] || return 1
        sleep 0.05
    done
}

out=$work/out
watcher=
runs=0
runs_are() { [ "$(grep -c 'Waiting for a change' "$out")" -eq "$1" ]; }
watch_in() { # a directory, then what to ask for
    : >"$out"
    runs=0
    local dir=$1
    shift
    (cd "$dir" && exec env --default-signal=INT "$sloppy" test --watch "$@") >"$out" 2>&1 </dev/null &
    watcher=$!
}
# What the run after the last one said, once it's over: the tests it ran, in order, and nothing else.
ran=
next_run() { # what's being waited for
    runs=$((runs + 1))
    within 120 runs_are "$runs" || { fail "$1: there was no run"; tail -20 "$out"; }
    ran=$(awk -v want="$runs" '/Waiting for a change/ { n++; next } n == want - 1 && /^(ok|FAILED|SKIP) / { sub(/^(ok|FAILED|SKIP) +/, ""); printf "%s, ", $0 }' "$out")
    ran=${ran%, }
    ran_sorted=$(awk -v want="$runs" '/Waiting for a change/ { n++; next } n == want - 1 && /^(ok|FAILED|SKIP) / { sub(/^(ok|FAILED|SKIP) +/, ""); print }' "$out" | sort | tr '\n' '|')
}
last_run_says() { awk -v want="$runs" '/Waiting for a change/ { n++; next } n == want - 1' "$out" | grep -q "$1"; }
stop_watcher() {
    kill -TERM "$watcher"
    wait "$watcher" 2>/dev/null
}

one=$work/one
mkdir -p "$one"
write_one() { # what two() gives, what three() gives, what the test of three expects, and a line for the top
    cat >"$one/a.slop" <<EOF
$4
import std/process
import std/fs
import std/env

type Shape =
  | Circle { r: int }
  | Square { side: int }

fn two(): int { return $1 }
fn three(): int { return $2 }
fn both(): int { return two() + three() }
fn area(s: Shape): int {
  return match s {
    Shape.Circle { r } => 3 * r * r
    Shape.Square { side } => side * side
  }
}
fn apply(f: fn(int): int, x: int): int { return f(x) }
fn double(x: int): int { return x * two() }
fn note(what: string) {
  let _ = fs.append(env.get("SELECT_LOG") ?? "/dev/null", "\${what}\n")
}

fixture counter(): int {
  note("counter")
  provide three()
}

test "uses two" { assert two() == 2 }
test "uses three" { assert three() == $3 }
test "uses both" { assert both() == 5 }
test "uses neither" { assert 1 + 1 == 2 }
test "through a function value" { assert apply(double, 4) == 8 }
test "in a child, for its timeout" (timeout: "20s") { assert two() + 1 == 3 }
test "its fixture uses three" { assert try use(counter) == 3 }
test "a shape" { assert area(Shape.Square { side: 3 }) == 9 }
test "reads a file" { assert fs.exists("a.slop") }
test "reads what it wrote" {
  let path = "\${env.get("TMPDIR") ?? "/tmp"}/select-scratch.txt"
  try fs.writeText(path, "hello")
  assert try fs.readText(path) == "hello"
}
test "starts a process" { assert (try process.run(["true"])).code == 0 }
EOF
}
always="reads a file, starts a process"
write_one 2 3 3 ""
watch_in "$one" a.slop
next_run "the first run"
is "the first run is every test" "uses two, uses three, uses both, uses neither, through a function value, in a child, for its timeout, its fixture uses three, a shape, reads a file, reads what it wrote, starts a process" "$ran"
check "and says nothing of leaving any out" sh -c "! grep -q 'aren.t run' '$out'"

write_one "1 + 1" 3 3 ""
next_run "an edit to a function"
is "an edit to a function runs what entered it: called, through a function value, and in a forked child" "uses two, uses both, through a function value, in a child, for its timeout, $always" "$ran"
check "and says how many it left" last_run_says "5 of 11 tests are as they were"

write_one "1 + 1" 3 3 "// a line at the top, which moves every other line"
next_run "a comment"
is "a comment, and every line moving, runs only what's always run" "$always" "$ran"

write_one "1 + 1" "2 + 1" 3 "// a line at the top, which moves every other line"
next_run "an edit to what a fixture calls"
is "an edit to what a test's fixture calls runs that test too" "uses three, uses both, its fixture uses three, $always" "$ran"

write_one "1 + 1" "2 + 1" 4 "// a line at the top, which moves every other line"
next_run "an edit to a test"
is "an edit to a test runs that test" "uses three, $always" "$ran"
check "which fails" last_run_says "^FAILED  uses three"
write_one "1 + 1" "2 + 1" 4 "// another line at the top"
next_run "a comment, with a test failing"
is "a test that failed is run again whatever changed" "uses three, $always" "$ran"
write_one "1 + 1" "2 + 1" 3 "// another line at the top"
next_run "the test put right"
is "and once more when it's put right" "uses three, $always" "$ran"
write_one "1 + 1" "2 + 1" 3 "// and another"
next_run "a comment, with it passing"
is "and then it's left like the rest" "$always" "$ran"

sed -i 's/Square { side } => side \* side$/Square { side } => side * side * 1/' "$one/a.slop"
next_run "an edit to a match arm"
is "an edit inside a function that one test enters runs that one" "a shape, $always" "$ran"
stop_watcher
is "the watcher's records go with it" "" "$(ls "$TMPDIR" | grep sloppy-select)"

# What a test reads is as good as its code when `rerunOn` names it, as a change to it runs everything.
proj=$work/proj
mkdir -p "$proj/src/lib" "$proj/src/a" "$proj/src/b" "$proj/testdata" "$proj/other"
cat >"$proj/sloppy.scoop" <<'EOF'
source: "src"
test: { rerunOn: ["testdata/**"] }
EOF
write_lib() { printf 'pub fn shared(): int { return %s }\npub fn alone(): int { return %s }\n' "$1" "$2" >"$proj/src/lib/lib.slop"; }
write_lib 1 2
echo rows >"$proj/testdata/rows.csv"
echo more >"$proj/other/more.csv"
cat >"$proj/src/a/a.slop" <<'EOF'
import lib
import std/fs
import std/env

fixture server(lifetime: .Run): int {
  let _ = fs.append(env.get("SELECT_LOG") ?? "/dev/null", "start server\n")
  provide lib.alone() + 5430
}

test "a: shared" { assert lib.shared() == 1 }
test "a: the run's fixture" { assert try use(server) == 5432 }
test "a: reads what rerunOn names" { assert (try fs.readText("testdata/rows.csv")).trim() != "" }
test "a: reads what it doesn't" { assert (try fs.readText("other/more.csv")).trim() != "" }
EOF
cat >"$proj/src/b/b.slop" <<'EOF'
import lib

test "b: shared" { assert lib.shared() == 1 }
test "b: nothing of the library's" { assert 2 + 2 == 4 }
EOF
: >"$SELECT_LOG"
watch_in "$proj"
next_run "a project's first run"
is "a project: the first run is every test" "a: shared, a: the run's fixture, a: reads what rerunOn names, a: reads what it doesn't, b: shared, b: nothing of the library's" "$ran"
write_lib "2 - 1" 2
next_run "an edit to a function two packages use"
is "an edit to a library runs what entered it, in each package" "a: shared, a: reads what it doesn't, b: shared" "$ran"
write_lib "2 - 1" "1 + 1"
next_run "an edit to what a fixture for the whole run calls"
is "an edit to what a run's fixture is made of runs what asked for it" "a: the run's fixture, a: reads what it doesn't" "$ran"
is "and the fixture is set up again" 2 "$(grep -c 'start server' "$SELECT_LOG")"
echo "more rows" >>"$proj/testdata/rows.csv"
next_run "an edit to a file rerunOn names"
is "an edit to what rerunOn names runs every test" "a: shared, a: the run's fixture, a: reads what rerunOn names, a: reads what it doesn't, b: shared, b: nothing of the library's" "$ran"
echo >>"$proj/src/b/b.slop"
next_run "an empty line"
is "and after it they're left again" "a: reads what it doesn't" "$ran"
stop_watcher

# Shared out over processes, each writes down its own, and one that's killed in a test leaves that test to be run.
write_one 2 3 3 ""
watch_in "$one" --jobs 3 a.slop
next_run "--jobs: the first run"
write_one "1 + 1" 3 3 ""
next_run "--jobs: an edit"
is "--jobs: the same tests are chosen, however they were shared out" "in a child, for its timeout|reads a file|starts a process|through a function value|uses both|uses two|" "$ran_sorted"
stop_watcher

# Without a watcher there's none of it: every test, and nothing kept.
(cd "$one" && "$sloppy" test a.slop) >"$out" 2>&1
is "a run that isn't watched: it passes" 0 "$?"
check "with every test" grep -qx "11 passed, 0 failed" "$out"
is "and nothing kept" "" "$(ls "$TMPDIR" | grep sloppy-select)"

# What a watcher that was killed left is removed by the next.
mkdir "$TMPDIR/sloppy-select-999999999"
echo old >"$TMPDIR/sloppy-select-999999999/x.ran"
watch_in "$one" a.slop
next_run "after a watcher that was killed"
check "what a watcher that's gone left is removed by the next" sh -c "! test -e '$TMPDIR/sloppy-select-999999999'"
is "and this one has its own" 1 "$(ls "$TMPDIR" | grep -c sloppy-select)"
stop_watcher

# Enter at the terminal runs them all.
if command -v script >/dev/null; then
    mkfifo "$work/keys"
    : >"$out"
    runs=0
    (cd "$one" && exec script -qfec "$sloppy test --watch a.slop" /dev/null <"$work/keys" >"$out" 2>&1) &
    watcher=$!
    exec 7>"$work/keys"
    next_run "at a terminal: the first run"
    check "at a terminal: it says what Enter does" grep -q "Enter runs them all" "$out"
    echo >>"$one/a.slop"
    next_run "at a terminal: an empty line"
    check "at a terminal: an edit that changes nothing leaves them" last_run_says "9 of 11 tests are as they were"
    printf '\n' >&7
    next_run "at a terminal: Enter"
    check "at a terminal: Enter runs every test" last_run_says "11 passed, 0 failed"
    exec 7>&-
    kill -TERM "$watcher" 2>/dev/null
    wait "$watcher" 2>/dev/null
fi

rm -rf "$work"
finish_tests
