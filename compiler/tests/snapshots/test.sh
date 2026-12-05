#!/usr/bin/env bash
# `snapshot` and samples in comments, from outside: what `sloppy test` writes, says and exits with for each.
guard_seconds=120
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.." || exit 1
test_area="snapshots"
sloppy=$PWD/build/sloppy
work=$PWD/build/snapshots_run
rm -rf "$work"
mkdir -p "$work"
unset CI SLOPPY_SNAPSHOT_UPDATE

program() { # how a line of the page starts
    cat >"$work/app.slop" <<SLOP
import std/test

fn page(lines: List<string>): string {
  return "<ul>\n\${lines.map(l => "  <li>$1\${l}</li>").join("\n")}\n</ul>\n"
}

test "the page" {
  test.snapshot("the page, as html", page(["tea", "milk"]))
}

test "after it" {
  assert page([]) == "<ul>\n\n</ul>\n"
}

fn main() {}
SLOP
}
kept=$work/snapshots/app/the_page__as_html.txt

# From another directory, as the snapshot is beside the source and not wherever the tests are run from.
run() { (cd / && "$sloppy" test "$@" "$work/app.slop") >"$work/out" 2>&1; }

program ""
run
is "a snapshot that isn't there is written, and the test passes" "0" "$?"
check "it's beside the source, named after it and the snapshot" test -f "$kept"
check "the run says which file is new" grep -q "^new     snapshot $kept" "$work/out"
is "it holds the text as it was" "$(printf '<ul>\n  <li>tea</li>\n  <li>milk</li>\n</ul>')" "$(cat "$kept")"

run
is "the same text passes" "0" "$?"
check "and nothing is said about the snapshot" sh -c "! grep -q snapshot '$work/out'"

program "- "
run
is "text that differs fails" "1" "$?"
check "the test with the snapshot is the one that fails" grep -q "^FAILED  the page" "$work/out"
check "the test after it still runs" grep -q "^ok      after it" "$work/out"
check "it says the first line that differs, in the snapshot's file" grep -q "^$kept:2: the snapshot \`the page, as html\` differs" "$work/out"
check "with the line as kept" grep -q "^  kept:   <li>tea</li>" "$work/out"
check "and as it is now" grep -q "^  now:    <li>- tea</li>" "$work/out"
check "the snapshot is left as it was" grep -q "<li>tea</li>" "$kept"

run --update
is "\`--update\` passes" "0" "$?"
check "it says which file it wrote" grep -q "^updated snapshot $kept" "$work/out"
check "the snapshot is what the text is now" grep -q "<li>- milk</li>" "$kept"

rm -r "$work/snapshots"
(cd / && CI=1 "$sloppy" test "$work/app.slop") >"$work/out" 2>&1
is "where \`CI\` is set, a snapshot that isn't there fails" "1" "$?"
check "it says there's none" grep -q "there's no snapshot \`the page, as html\` yet" "$work/out"
check "and writes none" test ! -e "$kept"

# One in a function a test calls, where the test program finds out it has a snapshot only after its own C is written.
cat >"$work/helper.slop" <<'SLOP'
import std/test { snapshot }

test fn kept(text: string) {
  snapshot("kept", text)
}

test "through a function" {
  kept("hello\n")
}

fn main() {}
SLOP
(cd "$work" && "$sloppy" test helper.slop) >"$work/out" 2>&1
is "a snapshot in a function a test calls builds and passes" "0" "$?"
check "and is written" test -f "$work/snapshots/helper/kept.txt"

# Called through a function's value, where there's no check after the call, it still fails its test.
cat >"$work/value.slop" <<'SLOP'
import std/test { snapshot }

test "through a value" {
  let hold = snapshot
  hold("held", "one\n")
}

fn main() {}
SLOP
(cd "$work" && "$sloppy" test value.slop) >"$work/out" 2>&1
is "one called through a function's value is written" "0" "$?"
sed -i 's/one/two/' "$work/value.slop"
(cd "$work" && "$sloppy" test value.slop) >"$work/out" 2>&1
is "and fails its test when it differs" "1" "$?"
check "which is said to have failed" grep -q "^FAILED  through a value" "$work/out"

# One that can't be read isn't taken for one that isn't there.
mkdir -p "$work/snapshots/helper/kept.txt.d" && rm "$work/snapshots/helper/kept.txt" && mv "$work/snapshots/helper/kept.txt.d" "$work/snapshots/helper/kept.txt"
(cd "$work" && "$sloppy" test helper.slop) >"$work/out" 2>&1
# In a function, with no tasks in the program, a failure ends the run, as a failed `assert` there does.
check "a snapshot that's a directory fails" test "$?" -ne 0
check "and says it can't be read" grep -q "can't be read" "$work/out"

# The name is a program's own without the import.
cat >"$work/own.slop" <<'SLOP'
fn snapshot(n: int): int {
  return n + 1
}

test "its own" {
  assert snapshot(1) == 2
}

fn main() {}
SLOP
(cd "$work" && "$sloppy" test own.slop) >"$work/out" 2>&1
is "a program can call something of its own \`snapshot\`" "0" "$?"

# A sample in a comment is a test: it's named after what the comment is on, and what fails in it is said at the comment's line.
cat >"$work/doc.slop" <<'SLOP'
// Half of it.
//
// ```slop
// assert half(4) == 2
// ```
//
// ```slop
// assert half(7) == 4
// ```
fn half(n: int): int {
  return n / 2
}

fn main() {}
SLOP
(cd "$work" && "$sloppy" test doc.slop) >"$work/out" 2>&1
is "a sample that fails makes the run fail" "1" "$?"
check "the sample that holds passes, under the name of what it's on" grep -q "^ok      half (example)$" "$work/out"
check "the one that doesn't fails" grep -q "^FAILED  half (example) 2$" "$work/out"
check "at its line in the comment" grep -q "^doc.slop:8: assertion failed: half(7) == 4" "$work/out"

finish_tests
