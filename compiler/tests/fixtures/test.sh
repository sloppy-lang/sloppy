#!/usr/bin/env bash
# Fixtures for a whole run, from outside: one host for everything that asks, however many packages and processes, and that it ends whichever way the run does.
guard_seconds=300
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.." || exit 1
test_area="fixtures"
ulimit -c 0
sloppy=$PWD/build/sloppy
work=$PWD/build/fixture_run
rm -rf "$work"
mkdir -p "$work"
export FIXTURE_LOG=$work/log
export XDG_CACHE_HOME=$work/cache # its own, to see which test programs stay there

within() { # seconds, then a command to keep trying
    local deadline=$((SECONDS + $1))
    shift
    until "$@"; do
        [ "$SECONDS" -lt "$deadline" ] || return 1
        sleep 0.05
    done
}
log_is() { [ "$(tr '\n' ' ' <"$FIXTURE_LOG" 2>/dev/null)" = "$1" ]; }
log_has_stop() { grep -qx "stop server" "$FIXTURE_LOG" 2>/dev/null; }
log_has_start() { grep -qx "start server" "$FIXTURE_LOG" 2>/dev/null; }
starts() { grep -c "^start server$" "$FIXTURE_LOG"; }
stops() { grep -c "^stop server$" "$FIXTURE_LOG"; }
fresh_log() { : >"$FIXTURE_LOG"; }
test_programs() { # how many of a program's are there, with those its hosts run
    find "$XDG_CACHE_HOME/sloppy" -path "*/programs/$1-*" -name "$1*-tests*" | wc -l
}

project=$work/project
mkdir -p "$project/shared" "$project/one" "$project/two"
echo 'source: "."' >"$project/sloppy.scoop"
cat >"$project/shared/shared.slop" <<'EOF'
import std/fs
import std/env

pub type Server: Marshal = { url: string, port: int }

pub fn note(what: string) {
  let path = env.get("FIXTURE_LOG") ?? "/dev/null"
  let _ = fs.append(path, "${what}\n")
}

pub fixture server(lifetime: .Run): Server {
  note("start server")
  defer note("stop server")
  provide Server { url: "http://localhost", port: 5432 }
}

pub fixture schema(lifetime: .Run): string {
  let s = try use(server)
  note("start schema")
  defer note("stop schema")
  provide "${s.url}/schema"
}

pub fixture perTest(): string {
  let s = try use(server)
  note("start perTest")
  defer note("stop perTest")
  provide "${s.url}/test"
}
EOF
cat >"$project/one/one_test.slop" <<'EOF'
import shared

test "one a" { assert (try use(shared.server)).port == 5432 }
test "one b" { assert (try use(shared.server)).url == "http://localhost" }
test "one c" { assert try use(shared.schema) == "http://localhost/schema" }
test "one d" { assert try use(shared.perTest) == "http://localhost/test" }
EOF
cat >"$project/two/two_test.slop" <<'EOF'
import shared

test "two a" { assert (try use(shared.server)).port == 5432 }
test "two b" { assert (try use(shared.server)).port == 5432 }
test "two c" { assert try use(shared.perTest) == "http://localhost/test" }
EOF

(cd "$project" && "$sloppy" test --sanitize --jobs 4 >"$work/out" 2>&1)
code=$?
is "two packages and four processes each: it passes" 0 "$code"
[ "$code" = 0 ] || cat "$work/out"
is "and started one server between them" 1 "$(starts)"
is "and stopped it once" 1 "$(stops)"
check "what uses it stops before it does" grep -q "stop schema" "$FIXTURE_LOG"
is "the schema's stop comes before the server's" "stop server" "$(tail -1 "$FIXTURE_LOG")"
is "one for each test that asked, and they're not shared" "$(grep -c '^start perTest$' "$FIXTURE_LOG")" "$(grep -c '^stop perTest$' "$FIXTURE_LOG")"
is "and no test program is left, nor a host's" "0 0" "$(test_programs one) $(test_programs two)"

# A host can go on once its package's tests have passed and their program has gone. It still has the file, which a sanitizer reads to say where.
outlasts=$work/outlasts
mkdir -p "$outlasts/one" "$outlasts/two"
echo 'source: "."' >"$outlasts/sloppy.scoop"
cat >"$outlasts/one/one.slop" <<'EOF'
link "late.c"

extern "late.h" {
  fn readFreed(): int
}

fixture server(lifetime: .Run): int {
  defer print("${readFreed()}")
  provide 1
}

test "one" { assert try use(server) == 1 }
EOF
printf '#include <stdint.h>\nint64_t readFreed(void);\n' >"$outlasts/one/late.h"
cat >"$outlasts/one/late.c" <<'EOF'
#include <stdlib.h>
#include "late.h"
int64_t readFreed(void) {
    int64_t *at = malloc(sizeof *at);
    free(at);
    return *(volatile int64_t *)at;
}
EOF
echo 'test "two" { assert true }' >"$outlasts/two/two.slop"
(cd "$outlasts" && "$sloppy" test --sanitize >"$work/out" 2>&1)
check "a mistake in C as a host ends, after its package's run: the report says where" grep -q "in readFreed .*/one/late.c:6" "$work/out"
is "and then its program has gone too" 0 "$(test_programs one)"

single=$work/single
mkdir -p "$single"
cat >"$single/a.slop" <<'EOF'
import std/fs
import std/env

type Info: Marshal = { name: string, sizes: List<int> }

fn note(what: string) {
  let path = env.get("FIXTURE_LOG") ?? "/dev/null"
  let _ = fs.append(path, "${what}\n")
}

fixture server(lifetime: .Run): Info {
  note("start server")
  defer note("stop server")
  print("this isn't in anything's way")
  provide Info { name: "a \"quoted\" name\nand a line", sizes: [1, 2, 3] }
}

fixture broken(lifetime: .Run): int {
  let bad: Result<int, Error> = Err(Error("no such thing"))
  provide try bad
}

fixture explodes(lifetime: .Run): int {
  panic("boom in setup")
  provide 1
}

fixture noDocker(lifetime: .Run): int {
  skip "no Docker here"
  provide 1
}

test "what's provided comes back whole" {
  let info = try use(server)
  assert info.name == "a \"quoted\" name\nand a line"
  assert info.sizes == [1, 2, 3]
}
test "and again" { assert (try use(server)).sizes.length == 3 }
test "in a child, for its timeout" (timeout: "20s") { assert (try use(server)).sizes.length == 3 }
test "setup failed" { print("got ${try use(broken)}") }
test "setup failed, and again" { print("got ${try use(broken)}") }
test "setup panicked" { print("got ${try use(explodes)}") }
test "skipped" { print("got ${try use(noDocker)}") }
EOF
fresh_log
"$sloppy" test --sanitize "$single/a.slop" >"$work/out" 2>&1
is "a mix of them fails" 1 "$?"
check "what's provided came back" grep -qx "ok      what's provided comes back whole" "$work/out"
check "from a test's own process too" grep -qx "ok      in a child, for its timeout" "$work/out"
check "a fixture that fails says why" grep -q "test failed with an error: no such thing" "$work/out"
check "and fails the test" grep -qx "FAILED  setup failed" "$work/out"
check "and every test that asks" grep -qx "FAILED  setup failed, and again" "$work/out"
check "a panic in one fails the test" grep -qx "FAILED  setup panicked" "$work/out"
check "and says why" grep -q "boom in setup" "$work/out"
check "one can skip" grep -qx "SKIP    skipped: no Docker here" "$work/out"
check "and that isn't an error" sh -c "! grep -q 'failed while ending' \"$work/out\""
is "and started once" 1 "$(starts)"
is "and stopped once" 1 "$(stops)"

"$sloppy" test --report "junit:$work/r.xml" "$single/a.slop" >"$work/out" 2>&1
is "a report of them" 1 "$?"
check "that's right about all of them" grep -q 'tests="7" failures="3" errors="0" skipped="1"' "$work/r.xml"

cat >"$single/nope.slop" <<'EOF'
type Handle = { n: fn(): int }
fixture nope(lifetime: .Run): Handle {
  provide Handle { n: () => 1 }
}
test "x" { assert (try use(nope)).n() == 1 }
EOF
"$sloppy" test "$single/nope.slop" >"$work/out" 2>&1
is "what can't be Marshal doesn't compile" 1 "$?"
check "and says so" grep -q "\`n\` is a function, so \`Handle\` can't be encoded" "$work/out"

ends_badly=$work/ends
mkdir -p "$ends_badly"
cat >"$ends_badly/a.slop" <<'EOF'
import std/fs
import std/env

fn note(what: string) {
  let path = env.get("FIXTURE_LOG") ?? "/dev/null"
  let _ = fs.append(path, "${what}\n")
}

fixture server(lifetime: .Run): int {
  note("start server")
  defer note("stop server")
  provide 1
}

test "panics" {
  assert try use(server) == 1
  panic("no!")
}
EOF
fresh_log
"$sloppy" test "$ends_badly/a.slop" >"$work/out" 2>&1
check "a test that panics fails" test "$?" -ne 0
is "and the host still ends" 1 "$(stops)"

cat >"$ends_badly/hang.slop" <<'EOF'
import std/fs
import std/env

fn note(what: string) {
  let path = env.get("FIXTURE_LOG") ?? "/dev/null"
  let _ = fs.append(path, "${what}\n")
}

fixture server(lifetime: .Run): int {
  note("start server")
  defer note("stop server")
  provide 1
}

test "hangs" {
  assert try use(server) == 1
  note("waiting")
  sleep(Duration.seconds(600))
}
EOF
fresh_log
"$sloppy" test --timeout 2 "$ends_badly/hang.slop" >"$work/out" 2>&1
is "a test that hangs hits the time limit" 124 "$?"
is "and the host still ends" 1 "$(stops)"

# Stopped from outside, once the test has got as far as waiting.
waiting_now() { grep -qx "waiting" "$FIXTURE_LOG" 2>/dev/null; }

for signal in INT TERM; do
    fresh_log
    setsid env --default-signal=INT,QUIT "$sloppy" test --timeout 0 "$ends_badly/hang.slop" >"$work/out" 2>&1 &
    runner=$!
    within 30 waiting_now || fail "$signal: the test never got going"
    kill "-$signal" "$runner"
    wait "$runner"
    code=$?
    if [ "$signal" = INT ]; then is "Ctrl-C ends the run" 130 "$code"; else is "SIGTERM ends the run" 143 "$code"; fi
    is "$signal: the host has ended by the time the run has" 1 "$(stops)"
    is "$signal: the test program stays to be looked at, as one that failed does, and the host's has gone" 1 "$(test_programs hang)"
done

# Nothing's left to say so, so what's looked at is that it gets done by itself.
fresh_log
setsid "$sloppy" test --timeout 0 "$ends_badly/hang.slop" >"$work/out" 2>&1 &
runner=$!
within 30 waiting_now || fail "kill -9: the test never got going"
kill -KILL "$runner"
wait "$runner" 2>/dev/null
check "kill -9 of the run: the host still ends" within 15 log_has_stop
is "only once" 1 "$(stops)"

# A host that fails, skips or panics releases what it made, so the run ends with the user's mistake and no leak report under it. As a directory,
# since LeakSanitizer missed the failed setup's error as a file, and with the language's own count, which the host keeps too.
leaks=$work/leaks
mkdir -p "$leaks"
cat >"$leaks/a_test.slop" <<'EOF'
fn failing(name: string): Result<string, Error> { return Err(Error("`${name}` didn't start")) }

fn boom(name: string) { panic("`${name}` fell over while ending") }

fixture broken(lifetime: .Run): string {
  let held = "held ${"x".repeat(2000)}"
  let started = try failing(held.slice(0, to: 4))
  provide "${held}${started}"
}

fixture explodes(lifetime: .Run): string {
  let held = "held ${"x".repeat(2000)}"
  if held.length > 0 { panic("boom in setup ${held.slice(0, to: 4)}") }
  provide held
}

fixture endsBadly(lifetime: .Run): string {
  let held = "held ${"x".repeat(2000)}"
  defer boom(held.slice(0, to: 4))
  provide held
}

fixture fine(lifetime: .Run): string {
  provide "fine ${"x".repeat(2000)}"
}

fixture onBroken(lifetime: .Run): string {
  let b = try use(broken)
  provide "${b}!"
}

fixture perTestOnBroken(): string {
  let b = try use(broken)
  provide "${b}?"
}

fixture skips(lifetime: .Run): string {
  let held = "held ${"x".repeat(2000)}"
  if held.length > 0 { skip "not here ${held.slice(0, to: 4)}" }
  provide held
}

test "setup fails" { let _ = try use(broken) }
test "setup panics" { let _ = try use(explodes) }
test "ends badly" { assert (try use(endsBadly)).length > 0 }
test "fails while one is held" { assert (try use(fine)).length == 1 }
test "in a child, holding one" (timeout: "20s") { assert (try use(fine)).length == 1 }
test "in a child, asking a broken one" (timeout: "20s") { let _ = try use(broken) }
test "one for the run on a broken one" { let _ = try use(onBroken) }
test "one for a test on a broken one" { let _ = try use(perTestOnBroken) }
test "one skips" { let _ = try use(skips) }
EOF
(cd "$work" && SLOPPY_CHECK_LEAKS=1 "$sloppy" test --sanitize leaks >"$work/out" 2>&1)
is "fixtures that fail: the run fails" 1 "$?"
check "with nothing leaked in any host" sh -c "! grep -q 'LeakSanitizer\|^leaked ' \"$work/out\""
check "and the failed setup's error said" grep -q "a_test.slop:43: test failed with an error: \`held\` didn't start" "$work/out"
check "and the panicked one's" grep -q "a fixture for the whole run: panic: boom in setup held" "$work/out"
check "and the one that panicked while ending" grep -q "a fixture for the whole run panicked while ending: \`held\` fell over while ending" "$work/out"
check "and what the test that failed while holding one said" grep -qx "FAILED  fails while one is held" "$work/out"
check "and the ones in children" grep -qx "FAILED  in a child, asking a broken one" "$work/out"
check "and the skip" grep -qx "SKIP    one skips: not here held" "$work/out"
is "and nothing after the host that panicked while ending, the last to end" "a fixture for the whole run panicked while ending: \`held\` fell over while ending" "$(tail -1 "$work/out")"
grep -q 'LeakSanitizer\|^leaked ' "$work/out" && sed 's/^/  | /' "$work/out" | head -40
SLOPPY_CHECK_LEAKS=1 "$sloppy" test --sanitize "$leaks/a_test.slop" >"$work/out" 2>&1
check "as a file, where only the host's own count would see a leak: nothing leaked" sh -c "! grep -q 'LeakSanitizer\|^leaked ' \"$work/out\""

# A package of several files, where the fixture is in one that isn't the first.
split=$work/split
mkdir -p "$split"
echo 'test "uses it" { assert try use(server) == 7 }' >"$split/a_test.slop"
cat >"$split/b.slop" <<'EOF'
fixture server(lifetime: .Run): int {
  provide 7
}
EOF
"$sloppy" test "$split" >"$work/out" 2>&1
is "a fixture in another file of the package" 0 "$?"

# Where the run's socket goes is gone once it's over.
tmp=$work/tmp
mkdir -p "$tmp"
TMPDIR=$tmp "$sloppy" test "$split" >"$work/out" 2>&1
is "with somewhere else for temporary files" 0 "$?"
is "and nothing's left there" "" "$(ls -A "$tmp")"

# Under `--watch` they're kept from one run to the next, unless what they're made of has changed.
warm=$work/warm
warm_out=$work/warm_out
mkdir -p "$warm"
write_warm_fixtures() { # what `greeting` says, the schema's column, what `second` adds, and a line to go at the top
    cat >"$warm/fixtures.slop" <<EOF
$4
import std/sql { Db }
import std/fs
import std/env
schema sqlite {
  create table things ($2 integer) strict;
}

fn note(what: string) {
  let _ = fs.append(env.get("FIXTURE_LOG") ?? "/dev/null", "\${what}\n")
}

fn greeting(): string { return "$1" }

fixture base(lifetime: .Run): string {
  let db = Db.open(":memory:").expect("opening it")
  db.migrate().expect("migrating it")
  note("start base")
  defer note("stop base")
  provide greeting()
}

fixture second(lifetime: .Run): string {
  let b = try use(base)
  note("start second")
  defer note("stop second")
  provide "\${b} $3"
}
EOF
}
write_warm_test() { printf 'test "uses both" {\n  assert (try use(second)).length > 0\n  assert %s\n}\n' "$1" >"$warm/a_test.slop"; }
count_of() { grep -c -- "^$1\$" "$FIXTURE_LOG"; }
passes() { grep -c 'that passed. Waiting for a change.' "$warm_out"; }
passes_are() { [ "$(passes)" -eq "$1" ]; }
warm_case=
watcher=
watch_tests_in() { # a directory, then what to ask for
    warm_case="$$-$RANDOM"
    fresh_log
    : >"$warm_out"
    local dir=$1
    shift
    (cd "$dir" && exec env --default-signal=INT WARM_CASE="$warm_case" "$sloppy" test --watch "$@") >"$warm_out" 2>&1 </dev/null &
    watcher=$!
}
of_this_case() { # what's still running
    local dir
    for dir in /proc/[0-9]*; do
        if grep -qzx "WARM_CASE=$warm_case" "$dir/environ" 2>/dev/null; then echo "${dir#/proc/}"; fi
    done
}
nothing_of_this_case() { [ -z "$(of_this_case)" ]; }
host_of() { # a fixture's name
    local pid
    for pid in $(of_this_case); do
        if tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null | grep -q -- "--fixture .*#$1 "; then echo "$pid"; fi
    done
}
passing_again() { # how many passes that makes, and what's being waited for
    within 120 passes_are "$1" || { fail "$2: it never passed"; sed 's/^/  | /' "$warm_out" | tail -15; }
}

write_warm_fixtures hello id more ""
write_warm_test "1 == 1"
watch_tests_in "$warm" .
passing_again 1 "under --watch, the first run"
is "under --watch: each is set up once" "1 1" "$(count_of "start base") $(count_of "start second")"
is "and not ended between runs" 0 "$(count_of "stop base")"
has_its_program() { [ -e "$(readlink "/proc/$(host_of "$1")/exe")" ]; }
check "and has the program it runs, though the run's has gone" has_its_program base
is "which leaves one for each" 2 "$(test_programs warm)"

write_warm_test "2 == 2"
passing_again 2 "an edit to a test"
is "an edit to a test keeps them" "1 1" "$(count_of "start base") $(count_of "start second")"

write_warm_fixtures hello id more "// everything has moved down a line"
passing_again 3 "a comment above them"
is "a line added above them keeps them" "1 1" "$(count_of "start base") $(count_of "start second")"

write_warm_fixtures changed id more ""
passing_again 4 "an edit to what a fixture calls"
is "an edit to what one calls replaces it, and what's using it" "2 2" "$(count_of "start base") $(count_of "start second")"
is "having ended them first" "1 1" "$(count_of "stop base") $(count_of "stop second")"
is "with what they ran" 2 "$(test_programs warm)"
check "and says which" grep -q "the fixture base changed, so it's being set up again\|the fixture second changed, so it's being set up again" "$warm_out"

write_warm_fixtures changed id extra ""
passing_again 5 "an edit to the second fixture"
is "an edit to one leaves what it uses" "2 3" "$(count_of "start base") $(count_of "start second")"

write_warm_fixtures changed renamed extra ""
passing_again 6 "an edit to the schema"
is "an edit to what it migrates replaces it" "3 4" "$(count_of "start base") $(count_of "start second")"

kill -KILL "$(host_of base)"
write_warm_test "3 == 3"
passing_again 7 "a host that was killed"
is "one that's died is set up again" "4 5" "$(count_of "start base") $(count_of "start second")"

kill -TERM "$watcher"
wait "$watcher"
is "SIGTERM ends the watcher" 143 "$?"
is "and everything it was keeping, which is all but the one that was killed" "3 5" "$(count_of "stop base") $(count_of "stop second")"
check "with nothing left" within 15 nothing_of_this_case
is "nor any test program" 0 "$(test_programs warm)"

base_has_stopped() { [ "$(count_of "stop base")" = 1 ]; }

for signal in INT KILL; do
    watch_tests_in "$warm" .
    passing_again 1 "$signal: the first run"
    kill "-$signal" "$watcher"
    wait "$watcher" 2>/dev/null
    check "$signal to the watcher: what it was keeping is ended" within 15 base_has_stopped
    check "$signal to the watcher: with nothing left" within 15 nothing_of_this_case
done

# Two packages that come to one fixture don't take turns replacing it.
watch_tests_in "$project"
passing_again 1 "a project, the first run"
is "a project: one server between its packages" 1 "$(starts)"
echo 'test "one more" { assert (try use(shared.server)).port == 5432 }' >>"$project/two/two_test.slop"
passing_again 2 "a project, an edit"
is "a project: and still one after an edit to one package" 1 "$(starts)"
kill -TERM "$watcher"
wait "$watcher"
is "a project: it's ended once" 1 "$(stops)"

# One that skips is asked again each run, and that's no reason to replace what became ready after it.
skips=$work/skips
mkdir -p "$skips"
cat >"$skips/a_test.slop" <<'EOF'
import std/fs
import std/env

fixture absent(lifetime: .Run): int {
  skip "not here"
  provide 1
}
fixture later(lifetime: .Run): int {
  let _ = fs.append(env.get("FIXTURE_LOG") ?? "/dev/null", "start later\n")
  provide 1
}
test "skips" { print("got ${try use(absent)}") }
test "uses the later one" { assert try use(later) == 1 }
EOF
watch_tests_in "$skips" .
passing_again 1 "a fixture that skips, the first run"
echo >>"$skips/a_test.slop"
passing_again 2 "a fixture that skips, an edit"
is "a fixture that skips doesn't replace what became ready after it" 1 "$(count_of "start later")"
kill -TERM "$watcher"
wait "$watcher"

# A setup that failed gets another go, as what was wrong needn't be in the code.
retry=$work/retry
mkdir -p "$retry"
cat >"$retry/a_test.slop" <<EOF
import std/fs

fixture needs(lifetime: .Run): string {
  provide try fs.readText("$retry/ready")
}
test "needs it" { assert try use(needs) == "yes" }
EOF
watch_tests_in "$retry" .
within 120 grep -q 'that failed. Waiting for a change.' "$warm_out" || fail "a failed setup: it never said so"
printf yes >"$retry/ready"
echo >>"$retry/a_test.slop"
passing_again 1 "a setup that failed"
kill -TERM "$watcher"
wait "$watcher"

# One whose scope's task panics while the tests have it fails that run, and is set up again for the next rather than kept.
panics=$work/panics
mkdir -p "$panics"
cat >"$panics/a_test.slop" <<'EOF'
import std/fs
import std/env

fixture shared(lifetime: .Run): int {
  let _ = fs.append(env.get("FIXTURE_LOG") ?? "/dev/null", "start shared\n")
  scope s {
    s.spawn(() => {
      sleep(Duration.millis(10))
      panic("the server died")
    })
    provide 1
  }
}
test "uses it" {
  assert try use(shared) == 1
  sleep(Duration.millis(200))
}
EOF
failures() { grep -c 'that failed. Waiting for a change.' "$warm_out"; }
failures_are() { [ "$(failures)" -eq "$1" ]; }
watch_tests_in "$panics" .
within 120 failures_are 1 || { fail "a host whose task panicked: the run didn't fail"; sed 's/^/  | /' "$warm_out" | tail -15; }
check "a host whose task panicked fails the run, and says why" grep -q "a fixture for the whole run failed, as it said above" "$warm_out"
sed -i 's/millis(200)/millis(201)/' "$panics/a_test.slop" # so the test runs again, as it passed itself
within 120 failures_are 2 || { fail "a host whose task panicked: the next run didn't fail too"; sed 's/^/  | /' "$warm_out" | tail -15; }
is "it's set up again for the next run" 2 "$(count_of "start shared")"
check "and that's said" grep -q "a task of the fixture shared panicked, so it's being set up again" "$warm_out"
is "and no run said it passed" 0 "$(passes)"
kill -TERM "$watcher"
wait "$watcher"

# What the compiler writes for a fixture for the whole run, as what encodes and decodes what it provides, is named its own way, so a program's
# names that are what it calls those underneath are the program's.
named=$work/named
mkdir -p "$named"
cat >"$named/a.slop" <<'EOF'
// A program's own names that are what the compiler calls what it writes for a fixture for the whole run.
type Info: Marshal = { name: string }
fn __fixture_use_server(): string { return "own use" }
fn __fixture_encode_server(v: int): string { return "own encode" }
fn __fixtureHostGive(): int { return 1 }
fn __fixtureHostSkip(): int { return 2 }
fn __fixtureUse(): int { return 3 }
fixture server(lifetime: .Run): Info {
  let __value = "v"
  let __text = "t"
  provide Info { name: "${__value}${__text}" }
}
test "the program's own names are its own" {
  let __fixture_json = 4
  assert (try use(server)).name == "vt"
  assert __fixture_use_server() == "own use"
  assert __fixture_encode_server(1) == "own encode"
  assert __fixtureHostGive() + __fixtureHostSkip() + __fixtureUse() + __fixture_json == 10
}
EOF
"$sloppy" test "$named/a.slop" >"$work/out" 2>&1
is "a program's own names beside a fixture for the whole run are its own" 0 "$?"
check "and its test passes" grep -qx "ok      the program's own names are its own" "$work/out"

rm -rf "$work"
finish_tests
