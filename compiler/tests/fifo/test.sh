#!/usr/bin/env bash
# `fs` on what isn't a file, from outside: a FIFO and a pipe as /dev/stdin, read and written the same in a program with tasks, which reads them in the task
# that asked while it waits on the reactor, as in one without, and in a test program, which always has tasks. And /dev/null, which only one without reads.
guard_seconds=120
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.." || exit 1
test_area="fifo"
sloppy=$PWD/build/sloppy
work=$PWD/build/fifo_run
rm -rf "$work"
mkdir -p "$work"

cat >"$work/plain.slop" <<'SLOP'
import std/env
import std/fs

fn main() {
  match fs.readText(env.get("FROM") ?? "") {
    Ok(text) => print("read: ${text.trim()}")
    Err(e) => print("can't: ${e}")
  }
  let to = env.get("TO") ?? ""
  if to != "" {
    match fs.writeText(to, "written\n") {
      Ok(_) => print("wrote")
      Err(e) => print("can't write: ${e}")
    }
  }
}
SLOP
# The same, with a task beside it, so the program has tasks.
sed 's/^fn main() {$/fn main() {\n  scope s {\n    s.spawn(() => {})\n  }/' "$work/plain.slop" >"$work/tasks.slop"
cat >"$work/tested.slop" <<'SLOP'
import std/env
import std/fs

test "reads a FIFO" {
  let text = try fs.readText(env.get("FROM") ?? "")
  assert text.trim() == "hello"
}
SLOP

"$sloppy" build -o "$work/plain" "$work/plain.slop" >"$work/build.out" 2>&1 && "$sloppy" build -o "$work/tasks" "$work/tasks.slop" >>"$work/build.out" 2>&1
is "both build" 0 "$?"
# A program with tasks has the scheduler's task for `main`.
carried "$sloppy" "$work/tasks.slop" "$work/tasks.carries"
carried "$sloppy" "$work/plain.slop" "$work/plain.carries"
check "and one has tasks while the other doesn't" sh -c "grep -qx 'sym main_task' '$work/tasks.carries' && [ -s '$work/plain.carries' ] && ! grep -qx 'sym main_task' '$work/plain.carries'"

for program in plain tasks; do
    rm -f "$work/in" "$work/out" "$work/got"
    mkfifo "$work/in" "$work/out"
    # The writer comes after the program has opened the FIFO, and something's reading the other one.
    (sleep 0.3; timeout 10 sh -c "echo hello >'$work/in'") &
    (timeout 10 cat "$work/out" >"$work/got") &
    FROM=$work/in TO=$work/out timeout 20 "$work/$program" >"$work/said" 2>&1
    wait
    is "$program: a FIFO a writer comes to later is read" "read: hello
wrote" "$(cat "$work/said")"
    is "$program: and one with a reader is written" "written" "$(cat "$work/got")"
    (timeout 10 sh -c "echo early >'$work/in'") &
    sleep 0.3
    FROM=$work/in timeout 20 "$work/$program" >"$work/said" 2>&1
    wait
    is "$program: a FIFO whose writer was there first is read" "read: early" "$(cat "$work/said")"
    is "$program: a pipe as /dev/stdin is read" "read: piped" "$(echo piped | FROM=/dev/stdin timeout 20 "$work/$program" 2>&1)"
done
# A device that isn't a terminal could be read without end, as /dev/zero would, so with tasks it's refused.
is "without tasks, /dev/null is read as empty" "read: " "$(FROM=/dev/null timeout 20 "$work/plain" 2>&1)"
is "with tasks, it's refused" "can't: can't read /dev/null: Invalid argument" "$(FROM=/dev/null timeout 20 "$work/tasks" 2>&1)"

rm -f "$work/in"
mkfifo "$work/in"
(sleep 0.3; timeout 10 sh -c "echo hello >'$work/in'") &
FROM=$work/in timeout 60 "$sloppy" test "$work/tested.slop" >"$work/said" 2>&1
is "a test program reads a FIFO" 0 "$?"
wait

rm -rf "$work"
finish_tests
