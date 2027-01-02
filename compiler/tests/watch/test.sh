#!/usr/bin/env bash
# `sloppy run --watch` and `sloppy test --watch`, on projects written here, with real edits to real files. Every wait is on something that can be seen, with a limit that's
# only there for when it never happens, so a busy machine makes it slower and not wrong. A process belongs to a case if PROCESS_CASE in its environment says so, as in
# tests/processes, and nothing is found or stopped any other way.
set -u
guard_seconds=1500
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
if [ "$(uname)" != Linux ]; then
    skip_all "tests/watch: this looks in /proc"
fi
sloppy=$PWD/build/sloppy
work=$PWD/build/watch
fixtures=$PWD/tests/processes
rm -rf "$work"
mkdir -p "$work"
. tests/idle.sh
out=$work/out
limit=120 # for anything that needs a compile, which might be the first of this library in this cache

hammer=$work/hammer
cc -O1 -pthread -o "$hammer" tests/watch/hammer.c || exit 1

test_area="watch"
within() { # seconds, then a command to keep trying
    local until_ms=$(($(date +%s%3N) + $1 * 1000))
    shift
    until "$@"; do
        [ "$(date +%s%3N)" -lt "$until_ms" ] || return 1
        sleep 0.02
    done
}
wait_for() { # what, seconds, then a command to keep trying
    local what=$1 seconds=$2
    shift 2
    if within "$seconds" "$@"; then pass "$what"; else
        fail "$what"
        sed 's/^/  | /' "$out" | tail -15
        describe_marked
    fi
}
# What this case has running, each with its parent, its state and which signals it blocks, ignores and catches, for a failure to show what didn't go.
describe_marked() {
    local pid
    [ -n "$case_mark" ] || return 0
    for pid in $(marked "$case_mark"); do
        echo "  running: $pid, ppid $(awk '/^PPid/ { print $2 }' "/proc/$pid/status" 2>/dev/null), $(tr '\0\n' '  ' <"/proc/$pid/cmdline" 2>/dev/null | cut -c1-100)"
        echo "    $(awk '/^(State|SigBlk|SigIgn|SigCgt):/ { printf "%s %s  ", $1, $2 }' "/proc/$pid/status" 2>/dev/null)"
    done
}

cases=0
case_mark=
watcher=
new_case() {
    cases=$((cases + 1))
    case_mark="$$-$cases"
}
marked() { # a case: the processes it has left, by exact number
    # One `grep` for all of them, as one each is a program for every process on the machine, each time this is asked.
    local file pid files=(/proc/[0-9]*/environ)
    grep -lzx "PROCESS_CASE=$1" "${files[@]}" 2>/dev/null | while read -r file; do
        pid=${file#/proc/}
        echo "${pid%/environ}"
    done
}
kill_marked() { # never by name: only what this test started has its mark
    local pid
    for pid in $(marked "$1"); do kill -KILL "$pid" 2>/dev/null; done
}
clean_up() {
    local i
    for ((i = 1; i <= cases; i++)); do kill_marked "$$-$i"; done
    [ -z "$watcher" ] || kill -KILL "$watcher" 2>/dev/null # for `script`, which has no mark
}
trap clean_up EXIT

nothing_left() { [ -z "$(marked "$case_mark")" ]; }
expect_clean() { # what, and how long it has
    local seconds=${2:-10}
    if within "$seconds" nothing_left; then pass "$1"; else
        fail "$1"
        local pid
        for pid in $(marked "$case_mark"); do echo "  left: $pid: $(tr '\0' ' ' <"/proc/$pid/cmdline" | cut -c1-100)"; done
        kill_marked "$case_mark"
    fi
    wait "$watcher" 2>/dev/null
}

# In a directory, with whatever settings come before `--`. SIGINT is put back, as a script has what it starts in the background ignore it.
watch_in() { # directory, settings, `--`, and what `sloppy` is asked
    new_case
    local dir=$1 settings=()
    shift
    while [ "$1" != -- ]; do
        settings+=("$1")
        shift
    done
    shift
    : >"$out"
    (cd "$dir" && exec env --default-signal=INT PROCESS_CASE="$case_mark" "${settings[@]}" "$sloppy" "$@") >"$out" 2>&1 </dev/null &
    watcher=$!
    disown "$watcher"
}
stop_watcher() {
    kill -TERM "$watcher" 2>/dev/null
    expect_clean "$1"
}
says() { grep -q -- "$1" "$out"; }
how_many() { grep -c -- "$1" "$out"; }
# These are functions so that waiting for one looks again each time. A `test "$(...)"` as an argument is only worked out the once.
count_is() { [ "$(how_many "$1")" "$2" "$3" ]; } # what to look for, then as `test` compares
marks_are() { [ "$(marked "$case_mark" | wc -w)" "$1" "$2" ]; }
connected_to_port() { [ -n "$(ss -Htn state established "dport = :$port" 2>/dev/null | head -n 1)" ]; }
workers_are() { [ "$(ls "/proc/$(program_pid)/task" | wc -l)" -ge "$1" ]; } # threads, with the blocking pool's if it has started
not_stopped() { ! grep -q 'State:.*T' "/proc/$1/status"; }
has_program() { [ -n "$(program_pid)" ]; }
children_of() { cat "/proc/$1/task/$1/children" 2>/dev/null; }
# What's running under the watcher that isn't the guard, which is another copy of the compiler.
program_pid() {
    local pid
    for pid in $(children_of "$watcher"); do
        [ "$(readlink "/proc/$pid/exe")" = "$sloppy" ] || echo "$pid"
    done
}
is_gone() { ! kill -0 "$1" 2>/dev/null; }
is_running() { kill -0 "$1" 2>/dev/null; }

port=
find_port() {
    port=$(sed -n 's/^port //p' "$out" | head -n 1)
    [ -n "$port" ]
}
body() { curl -s -m 10 "http://127.0.0.1:$port${1:-/}"; }
serves() { [ "$(body)" = "$1" ]; }
refuses() {
    curl -s -m 10 -o /dev/null "http://127.0.0.1:$port/"
    [ "$?" -eq 7 ]
}

# The program: a directory of its own, a package it imports, and C.
project=$work/project
mkdir -p "$project/app" "$project/lib/greet"
echo 'source: "."' >"$project/sloppy.scoop"
write_main() { # the version, and what to say after it, as code
    cat >"$project/app/main.slop" <<EOF
import std/http
import lib/greet
import std/io { stdout }

link "native.c"

extern "native.h" {
  fn native_number(): int
  fn native_pid(): int
}

fn main(): Result<void> {
  let server = try http.bind("127.0.0.1", 0)
  print("port \${server.port}")
  stdout.flush()
  http.app()
    .get("/", req => "$1 \${greet.word()} \${native_number()}${2:-}")
    .get("/pid", req => "\${native_pid()}")
    .get("/slow", req => {
      sleep(Duration.millis(600))
      return "slow $1"
    })
    .serve(server)
  print("stopped $1")
  stdout.flush()
  return Ok()
}
EOF
}
write_main v1
printf 'pub fn word(): string { return "hello" }\n' >"$project/lib/greet/greet.slop"
printf '#include "extra.h"\n#include <stdint.h>\n#include <unistd.h>\nint64_t native_number(void) { return NUMBER; }\nint64_t native_pid(void) { return getpid(); }\n' >"$project/app/native.c"
printf '#include <stdint.h>\nint64_t native_number(void);\nint64_t native_pid(void);\n' >"$project/app/native.h"
printf '#define NUMBER 7\n' >"$project/app/extra.h"

watch_in "$project" -- run --watch app
wait_for "it builds and starts" "$limit" find_port
wait_for "it's serving" "$limit" serves "v1 hello 7"
check "it says it built it, and that it's the watcher saying so" says '^\[watch\] built in [0-9]* ms, starting'
first_port=$port
first=$(body /pid)

write_main v2
wait_for "an edit restarts it" "$limit" serves "v2 hello 7"
check "it says what changed, and how long that took" says '^\[watch\] app/main.slop changed: rebuilt in [0-9]* ms, restarting'
check "the old one has gone" is_gone "$first"
check "the old one's drain ran" says "stopped v1"
check "the same socket means the same port, even asked for as 0" test "$port" = "$first_port"
second=$(body /pid)

printf 'fn main( {\n' >"$project/app/broken.slop"
wait_for "a broken edit is reported" "$limit" says "error:"
wait_for "and said to be that" "$limit" says "doesn't compile, so what was running still is"
check "what was running still is" is_running "$second"
check "and it's still serving" serves "v2 hello 7"
check "and it's the same process" test "$(body /pid)" = "$second"
rm "$project/app/broken.slop"
write_main v3
wait_for "a fix after that restarts it" "$limit" serves "v3 hello 7"
check "and what was running has gone" is_gone "$second"

write_main "v4" ' ${notDeclared}'
wait_for "a type error is the same" "$limit" says "notDeclared"
check "and it's still serving" serves "v3 hello 7"
write_main v4
wait_for "and fixing that is an edit" "$limit" serves "v4 hello 7"
# From somewhere else, so that this is the only thing to hear about.
sed 's/v4/v5/g' "$project/app/main.slop" >"$work/saving"
mv "$work/saving" "$project/app/main.slop"
wait_for "renaming over the file counts, as an editor does" "$limit" serves "v5 hello 7"

write_main v6 ' ${more()}'
wait_for "using what isn't there yet doesn't compile" "$limit" says "more"
count=$(how_many 'rebuilt in')
printf 'fn more(): string { return "more" }\n' >"$project/app/more.slop"
wait_for "a new file in the package counts" "$limit" serves "v6 hello 7 more"
rm "$project/app/more.slop"
wait_for "and deleting it" "$limit" says "more.slop changed\|\`more\`"
check "which leaves what's running" serves "v6 hello 7 more"
write_main v7
wait_for "and then it's fixed" "$limit" serves "v7 hello 7"

printf 'pub fn word(): string { return "hi" }\n' >"$project/lib/greet/greet.slop"
wait_for "an edit to an imported package counts" "$limit" serves "v7 hi 7"
printf 'pub fn other(): string { return "another" }\n' >"$project/lib/greet/other.slop"
wait_for "a new file in an imported package counts" "$limit" says "lib/greet changed\|lib/greet/other.slop changed"
printf 'pub fn word(): string { return other() }\n' >"$project/lib/greet/greet.slop"
wait_for "and it's in the program" "$limit" serves "v7 another 7"

printf '#include "extra.h"\n#include <stdint.h>\n#include <unistd.h>\nint64_t native_number(void) { return NUMBER + 1; }\nint64_t native_pid(void) { return getpid(); }\n' >"$project/app/native.c"
wait_for "an edit to C that \`link\` names counts" "$limit" serves "v7 another 8"
printf '#define NUMBER 20\n' >"$project/app/extra.h"
wait_for "and to a header that C includes" "$limit" serves "v7 another 21"
printf 'int64_t native_extra(void);\n#include <stdint.h>\nint64_t native_number(void);\nint64_t native_pid(void);\n' >"$project/app/native.h"
wait_for "and to a header \`extern\` names" "$limit" says "app/native.h changed"
check "still serving through that" serves "v7 another 21"
printf '#include <stdint.h>\nint64_t native_number(void);\nint64_t native_pid(void);\n' >"$project/app/native.h"
printf 'not C at all\n' >"$project/app/extra.h"
wait_for "broken C is reported" "$limit" says "failed:"
wait_for "broken C leaves what's running" "$limit" says "doesn't compile, so what was running still is"
check "and it's serving" serves "v7 another 21"
printf '#define NUMBER 30\n' >"$project/app/extra.h"
wait_for "fixed C restarts it" "$limit" serves "v7 another 31"
# Through a directory: what's included from there is found beside it, or in the package, which is on the C compiler's path.
mkdir -p "$project/app/defs"
printf '#define VALUE 11\n' >"$project/app/defs/value.h"
printf '#define BASE 20\n' >"$project/app/base.h"
printf '#include "value.h"\n#include "base.h"\n#define NUMBER (VALUE + BASE)\n' >"$project/app/defs/number.h"
printf '#include "defs/number.h"\n' >"$project/app/extra.h"
wait_for "C includes through a directory" "$limit" serves "v7 another 32"
printf '#define VALUE 12\n' >"$project/app/defs/value.h"
wait_for "an edit to what's included beside that counts" "$limit" serves "v7 another 33"
printf '#define BASE 18\n' >"$project/app/base.h"
wait_for "and to what it finds in the package" "$limit" serves "v7 another 31"

echo >>"$project/sloppy.scoop"
wait_for "an edit to sloppy.scoop counts" "$limit" says "sloppy.scoop changed"

# What isn't part of it is nothing: only one rebuild comes of all this and the one edit after it.
wait_for "and that one has finished" "$limit" serves "v7 another 31"
count=$(how_many 'rebuilt in')
: >"$project/app/notes.txt"
: >"$project/app/.hidden.slop"
: >"$project/app/main.slop.swp"
mkdir "$project/app/data"
printf 'noise\n' >"$project/app/program.log"
rm "$project/app/program.log" "$project/app/.hidden.slop"
write_main v8
wait_for "after files that aren't part of it, an edit is seen" "$limit" serves "v8 another 31"
check "and only that: one rebuild, not one for each" count_is 'rebuilt in' -eq "$((count + 1))"

# Several saves in a row are one change. Past the last, what's serving has to be the last. A build that's thrown away is a build too.
builds() { echo "$(($(how_many 'rebuilt in') + $(how_many 'while that was building')))"; }
count=$(builds)
for version in 1 2 3 4 5; do write_main "q$version"; done
wait_for "five quick saves end on the last version" "$limit" serves "q5 another 31"
rebuilds=$(($(builds) - count))
check "five quick saves are one or two rebuilds: $rebuilds" test "$rebuilds" -ge 1 -a "$rebuilds" -le 2

# Saves that keep coming, closer together than it waits for: one build, as long as this machine really did keep them that close.
count=$(builds)
longest=0
last=$(date +%s%3N)
for version in 1 2 3 4 5 6 7 8 9 10 11 12; do
    write_main "s$version"
    sleep 0.02
    now=$(date +%s%3N)
    [ "$((now - last))" -le "$longest" ] || longest=$((now - last))
    last=$now
done
wait_for "saves that keep coming end on the last version" "$limit" serves "s12 another 31"
rebuilds=$(($(builds) - count))
if [ "$longest" -le 40 ]; then
    check "saves that keep coming are one rebuild: $rebuilds" test "$rebuilds" -eq 1
else
    echo "  not checking how many rebuilds saves that keep coming are: there were $longest ms between two of them on this machine"
fi

# With the first version broken so badly that nothing's been read past it, what it didn't read still counts, and only once.
reports=$(how_many 'still is')
printf 'fn main( {\n' >"$project/app/broken.slop"
wait_for "broken for the next one: that's reported" "$limit" count_is 'still is' -gt "$reports"
reports=$(how_many 'still is')
printf 'pub fn word(): string { return other() }\n// and more\n' >"$project/lib/greet/greet.slop"
wait_for "broken for the next one: an edit to what it imports is reported" "$limit" count_is 'still is' -gt "$reports"
reports=$(how_many 'still is')
sleep 1
check "a change to what a broken build didn't read isn't built over and over" count_is 'still is' -eq "$reports"
rm "$project/app/broken.slop"
write_main s13
wait_for "and it's fixed" "$limit" serves "s13 another 31"

# A program that has been stopped still hears that it has to go, without waiting to be killed.
before=$(program_pid)
kill -STOP "$before"
write_main s14
wait_for "a program that's been stopped is replaced" "$limit" serves "s14 another 31"
check "it could go without being killed" test "$(how_many "didn't stop")" -eq 0
check "and it has gone" is_gone "$before"

# A server's drain still happens: what's in progress finishes, in what's being replaced.
body /slow >"$work/slow_answer" &
slow=$!
within 10 connected_to_port
write_main s15
wait_for "an edit with a request in progress restarts it" "$limit" serves "s15 another 31"
wait "$slow"
check "and that request was answered, by the old version" test "$(cat "$work/slow_answer")" = "slow s14"

# What it does for a client that hasn't said anything yet, and there's no telling when a restart will come. So it comes here, straight to the program.
exec 3<>"/dev/tcp/127.0.0.1/$port"
within 10 connected_to_port
sleep 0.05 # for it to have been accepted, which can't be seen
told_at=$(date +%s%3N)
kill -TERM "$(program_pid)"
sleep 0.02
(trap '' PIPE; printf 'GET / HTTP/1.1\r\nHost: x\r\n\r\n' >&3) 2>/dev/null # if it's closed, that's for the check below to say, rather than the end of this script
sent_at=$(date +%s%3N)
answer=$(timeout 10 cat <&3)
exec 3<&- 3>&-
if [ "$((sent_at - told_at))" -lt 80 ]; then
    case $answer in
    *"Connection: close"*"s15 another 31") pass "a request just after it's told to stop, on a connection it had accepted, is answered" ;;
    *) fail "a request just after it's told to stop, on a connection it had accepted, is answered: [$answer]" ;;
    esac
else
    echo "  not checking a request just after it's told to stop: that took $((sent_at - told_at)) ms on this machine"
fi
wait_for "and with that, it's ended by itself" 10 says "it exited with 0"
ports=$(how_many '^port ')
write_main s16
wait_for "and it's started again by an edit" "$limit" count_is '^port ' -gt "$ports"
port=$(sed -n 's/^port //p' "$out" | tail -n 1)
wait_for "serving" "$limit" serves "s16 another 31"

# One that's never going to say anything can only have that moment.
exec 3<>"/dev/tcp/127.0.0.1/$port"
within 10 connected_to_port
sleep 0.05
kill -TERM "$(program_pid)"
timeout 3 cat <&3 >/dev/null
check "a connection with nothing to say goes well before the time a drain has" test "$?" -eq 0
exec 3<&- 3>&-
wait_for "and that's it ended" 10 count_is 'it exited with 0' -eq 2
ports=$(how_many '^port ')
write_main s17
wait_for "and started again" "$limit" count_is '^port ' -gt "$ports"
port=$(sed -n 's/^port //p' "$out" | tail -n 1)
wait_for "serving" "$limit" serves "s17 another 31"

stop_watcher "SIGTERM: nothing's left"
check "SIGTERM: the program got to stop properly" says "stopped s17"
check "and the port's free" refuses

# A compiler that says when it has started, and waits to be let go, so that edits can land exactly while it's going. It's clang, which
# a build runs to prepare the program's own C again when that has changed, as its header has below.
mkdir -p "$work/held"
cat >"$work/held/clang" <<EOF
#!/bin/sh
: >"$work/compiling"
until [ -e "$work/go" ]; do sleep 0.01; done
exec "$(command -v clang)" "\$@"
EOF
chmod +x "$work/held/clang"
write_main r1
: >"$work/go"
watch_in "$project" SLOPPY_CC="$work/held/clang" XDG_CACHE_HOME="${XDG_CACHE_HOME:-$HOME/.cache}/sloppy-watch-held" -- run --watch app
wait_for "with a slow compiler: it starts" "$limit" find_port
wait_for "with a slow compiler: it serves" "$limit" serves "r1 another 31"
rm -f "$work/go" "$work/compiling"
echo "// changed" >>"$project/app/native.h"
write_main r2
wait_for "the next build has started" "$limit" test -e "$work/compiling"
write_main r3
: >"$work/go"
wait_for "an edit during a build is built next, and what's serving ends up on it" "$limit" serves "r3 another 31"
check "it said so" says "changed while that was building"
check "and what that build made never ran" test "$(grep -c 'r2' "$out")" -eq 0
stop_watcher "with a slow compiler: nothing's left"

hang_project=$work/hang
mkdir -p "$hang_project"
cp "$fixtures/hang.slop" "$fixtures/support.c" "$fixtures/support.h" "$hang_project/"
is_ready() { [ -e "$work/ready" ]; }
hanging() { # the rest of the settings
    rm -f "$work/ready"
    watch_in "$hang_project" PROC_READY="$work/ready" "$@" -- run --watch hang.slop
    within "$limit" is_ready || fail "it never got as far as being stuck: $(tail -3 "$out")"
}
for signal in KILL TERM INT HUP; do
    hanging PROC_CHILD="sleep 1000"
    kill "-$signal" "$watcher"
    expect_clean "SIG$signal to the watcher: nothing's left"
done
hanging PROC_CHILD="sleep 1000 & sleep 1000 & wait"
wait_for "the watcher's child and what that started are running" 10 marks_are -ge 5
kill -KILL "$watcher"
expect_clean "SIGKILL to the watcher: and what the program started"

told_to_stop() { # the signal. Sets `code`, what the watcher says about itself.
    new_case
    rm -f "$work/ready"
    (cd "$hang_project" && exec env --default-signal=INT PROCESS_CASE="$case_mark" PROC_READY="$work/ready" "$sloppy" run --watch hang.slop) >"$out" 2>&1 </dev/null &
    local mine=$!
    within "$limit" is_ready
    kill "-$1" "$mine"
    wait "$mine"
    code=$?
}
told_to_stop TERM
check "SIGTERM: exits as a signal would" test "$code" -eq 143
told_to_stop INT
check "SIGINT: exits as a signal would" test "$code" -eq 130

# What a program left in its group goes with it, even if it's ignoring being told.
hanging PROC_CHILD="trap '' TERM; sleep 1000"
wait_for "a program that started something: that's running" 10 marks_are -ge 4
running=$(marked "$case_mark" | wc -w)
rm -f "$work/ready"
echo >>"$hang_project/hang.slop"
wait_for "a program that started something: the next one starts" "$limit" is_ready
wait_for "a program that started something: and what the old one started has gone" 10 marks_are -eq "$running"
kill -TERM "$watcher"
expect_clean "that: nothing's left"

watch_in "$hang_project" -- run --watch hang.slop sloppy
wait_for "\$SLOPPY says what ran it, as without --watch" "$limit" says "^$sloppy\$"
stop_watcher "that: nothing's left"

hanging PROC_IGNORE_TERM=1
stuck=$(program_pid)
rm -f "$work/ready"
echo >>"$hang_project/hang.slop"
wait_for "a program that ignores SIGTERM: it's killed, and says so" 30 says "didn't stop in 7 s, so it's being killed"
wait_for "a program that ignores SIGTERM: what follows it starts" "$limit" is_ready
check "a program that ignores SIGTERM: it's gone" is_gone "$stuck"
kill -TERM "$watcher"
sleep 0.2 # asked once. Only a second asking means now.
kill -TERM "$watcher"
expect_clean "asked a second time, it doesn't wait for a program that ignores SIGTERM" 4
: >"$out"

# The program's own C is prepared by a compiler that never finishes, into a cache that has nothing of it.
mkdir -p "$work/hanging"
ln -sf "$fixtures/hanging_cc.sh" "$work/hanging/clang"
rm -f "$work/ready"
watch_in "$hang_project" SLOPPY_CC="$work/hanging/clang" PROC_READY="$work/ready" XDG_CACHE_HOME="${XDG_CACHE_HOME:-$HOME/.cache}/sloppy-watch-hanging" -- run --watch hang.slop
within "$limit" is_ready
kill -KILL "$watcher"
expect_clean "SIGKILL to the watcher during a build: the compiler goes, and what it started"
rm -f "$work/ready"
watch_in "$hang_project" SLOPPY_CC="$work/hanging/clang" PROC_READY="$work/ready" XDG_CACHE_HOME="${XDG_CACHE_HOME:-$HOME/.cache}/sloppy-watch-hanging" -- run --watch hang.slop
within "$limit" is_ready
kill -TERM "$watcher"
expect_clean "SIGTERM to the watcher during a build: the same"

solo=$work/solo
mkdir -p "$solo"
write_solo() { printf 'import std/io { stdout }\nfn main(args: List<string>) {\n  print("%s ${args.join(",")}")\n  stdout.flush()\n  exit(%s)\n}\n' "$1" "$2" >"$solo/solo.slop"; }
write_solo first 3
watch_in "$solo" -- run --watch solo.slop one two
wait_for "what a program prints goes straight through, with its arguments" "$limit" says '^first one,two$'
wait_for "a program that exits: it says with what, and that it's waiting" "$limit" says 'it exited with 3. Waiting for a change.'
check "and the watcher is still there" is_running "$watcher"
write_solo second 0
wait_for "and the next edit runs it again" "$limit" says '^second one,two$'
wait_for "exiting with 0 is no different" "$limit" says 'it exited with 0. Waiting for a change.'
printf 'extern "signal.h" {\n  fn raise(sig: i32): i32\n}\nfn main() {\n  let _ = raise(6)\n}\n' >"$solo/solo.slop"
wait_for "ending by a signal says so" "$limit" says 'it was ended by signal 6'
stop_watcher "a program that has ended, SIGTERM to the watcher: nothing's left"

# It can be started with nothing to run yet, and for what's asked for to arrive.
rm -f "$solo/solo.slop"
watch_in "$solo" -- run --watch solo.slop
wait_for "what isn't there yet is an error" "$limit" says "doesn't compile"
write_solo arrived 0
wait_for "and it runs when it is" "$limit" says '^arrived $'
stop_watcher "that: nothing's left"

# An import of what isn't there, a directory or two down.
nested=$work/nested
mkdir -p "$nested"
echo 'source: "."' >"$nested/sloppy.scoop"
printf 'import a/b/c\nfn main() {\n  print(c.word())\n}\n' >"$nested/nested.slop"
watch_in "$nested" -- run --watch nested.slop
wait_for "an import of what isn't there is an error" "$limit" says "no package called"
# With a moment between them, so that it has time to see each and needs to be looking further down for the next.
mkdir -p "$nested/a"
sleep 0.2
mkdir -p "$nested/a/b"
sleep 0.2
mkdir -p "$nested/a/b/c"
sleep 0.2
printf 'pub fn word(): string { return "came along" }\n' >"$nested/a/b/c/c.slop"
wait_for "and it runs when it's made, through directories that weren't there" "$limit" says '^came along$'
stop_watcher "that: nothing's left"

# An `extern` header's own includes: what's prepared of a header is kept while what it's made from is the same. The watcher and that cache go by the
# same files, so the build a change starts prepares it again.
headers=$work/headers
mkdir -p "$headers/defs"
printf 'import std/io { stdout }\nextern "api.h" {\n  fn level(): int\n}\nfn main() {\n  print("level ${level()}")\n  stdout.flush()\n}\n' >"$headers/headers.slop"
printf '#include <stdint.h>\n#include "defs/level.h"\nstatic int64_t level(void) { return LEVEL + BASE; }\n' >"$headers/api.h"
printf '#include "base.h"\n#define LEVEL 1\n' >"$headers/defs/level.h"
printf '#define BASE 10\n' >"$headers/base.h"
watch_in "$headers" -- run --watch headers.slop
wait_for "a program with an extern header runs" "$limit" says '^level 11$'
printf '#include "base.h"\n#define LEVEL 2\n' >"$headers/defs/level.h"
wait_for "an edit to what that header includes is prepared again" "$limit" says '^level 12$'
printf '#define BASE 20\n' >"$headers/base.h"
wait_for "and to what that includes from the program's directory" "$limit" says '^level 22$'
printf '#define BASE 30\n' >"$headers/defs/base.h"
wait_for "and a header that's new beside it, which C finds first" "$limit" says '^level 32$'
stop_watcher "that: nothing's left"

# What SQL is made from goes into the program too.
sql=$work/sql
mkdir -p "$sql/db"
printf 'create table items (id integer primary key);\n' >"$sql/db/001_items.sql"
cat >"$sql/sql.slop" <<'EOF'
import std/sql { Db, DbError }

schema sqlite "db"

fn main(): Result<void, DbError> {
  let db = try Db.open(":memory:")
  defer db.close()
  print("ran")
  return Ok()
}
EOF
watch_in "$sql" -- run --watch sql.slop
wait_for "a program with a schema runs" "$limit" says '^ran$'
printf 'create table items (id integer primary key, name text);\n' >"$sql/db/001_items.sql"
wait_for "an edit to a migration counts" "$limit" says "db/001_items.sql changed"
printf 'create table more (id integer primary key);\n' >"$sql/db/002_more.sql"
wait_for "a new migration counts" "$limit" says "sql/db changed\|db changed"
stop_watcher "that: nothing's left"

# What `build.files` takes in goes into the program too: a directory that wasn't there, an edit, and a new file in a new directory.
embedded=$work/embedded
mkdir -p "$embedded"
cat >"$embedded/page.slop" <<'EOF'
import std/build
import std/io { stdout }

let page = build.files("dist", optional: true)

fn main() {
  print("page ${page.names().length} ${page.text("index.html") ?? "none"}")
  stdout.flush()
}
EOF
watch_in "$embedded" -- run --watch page.slop
wait_for "a program with no files to take in yet runs" "$limit" says '^page 0 none$'
mkdir -p "$embedded/dist"
printf 'one' >"$embedded/dist/index.html"
wait_for "a directory to take in that wasn't there counts" "$limit" says '^page 1 one$'
printf 'two' >"$embedded/dist/index.html"
wait_for "an edit to a file it took in counts" "$limit" says '^page 1 two$'
mkdir -p "$embedded/dist/assets"
printf 'x' >"$embedded/dist/assets/app.js"
wait_for "a new file in a new directory in it counts" "$limit" says '^page 2 two$'
stop_watcher "that: nothing's left"

# A mistake in a file that's read while the program is built can stop the build, as `config.load` holds the settings it names to their type. Once that's built,
# it's a file the program reads when it runs, which doesn't count, and which it can write, as this one does each time it starts.
settings=$work/settings
mkdir -p "$settings/config"
cat >"$settings/settings.slop" <<'EOF'
import std/config
import std/fs
import std/io { stdout }

type App = { port: int }

fn main(): Result<void> {
  let app = try config.load<App>("config/app.scoop", profiles: [])
  try fs.writeText("config/app.scoop", "port: ${app.port + 1}\n")
  print("port ${app.port}")
  stdout.flush()
  return Ok()
}
EOF
printf 'prot: 1\n' >"$settings/config/app.scoop"
watch_in "$settings" -- run --watch settings.slop
wait_for "a mistake in a settings file stops the build" "$limit" says "that doesn't compile"
printf 'port: 1\n' >"$settings/config/app.scoop"
wait_for "putting it right counts" "$limit" says '^port 1$'
sleep 0.5
check "what the program writes there doesn't" count_is 'changed' -eq 1
printf 'prot: 5\n' >"$settings/config/app.scoop"
echo >>"$settings/settings.slop"
wait_for "a mistake there stops a later build too" "$limit" count_is "that doesn't compile" -eq 2
printf 'port: 5\n' >"$settings/config/app.scoop"
wait_for "and putting that right counts as well" "$limit" says '^port 5$'
stop_watcher "that: nothing's left"

# A function that makes a package can read files that its call doesn't name.
made=$work/made
mkdir -p "$made/tables"
echo 'source: "."' >"$made/sloppy.scoop"
cat >"$made/tables/tables.slop" <<'EOF'
import std/build
import std/fs

pub fn table(path: string): Result<build.PackageSource, Error> {
  let other = (try fs.readText(path)).trim()
  let count = (try fs.readText(other)).trim()
  if count == "" { return Err(Error("${other} says nothing")) }
  return Ok(build.PackageSource.of("pub fn length(): int { return ${count} }"))
}
EOF
cat >"$made/main.slop" <<'EOF'
import std/io { stdout }
import tables

let people = tables.table("people.txt")

fn main() {
  print("length ${people.length()}")
  stdout.flush()
}
EOF
printf 'more.txt\n' >"$made/people.txt"
printf '\n' >"$made/more.txt"
watch_in "$made" -- run --watch .
wait_for "a mistake in a file that such a function reads stops the build" "$limit" says "that doesn't compile"
printf '1\n' >"$made/more.txt"
wait_for "putting it right counts, though the call doesn't name it" "$limit" says '^length 1$'
printf '2\n' >"$made/more.txt"
wait_for "and so does an edit after that" "$limit" says '^length 2$'
stop_watcher "that: nothing's left"

# Links: a file that's reached through one, whose real directory is somewhere else.
linked=$work/linked
mkdir -p "$linked/real" "$linked/here"
write_linked() { printf 'import std/io { stdout }\nfn main() {\n  print("%s")\n  stdout.flush()\n}\n' "$1" >"$linked/real/linked.slop"; }
write_linked one
ln -s ../real/linked.slop "$linked/here/linked.slop"
watch_in "$linked" -- run --watch here
wait_for "a package with a file that's a link runs" "$limit" says '^one$'
write_linked two
wait_for "an edit where it really is counts" "$limit" says '^two$'
stop_watcher "that: nothing's left"

"$sloppy" build -o "$work/fds" "$fixtures/fds.slop" || exit 1
expected_fds=$("$work/fds" 2>/dev/null </dev/null)
watch_in "$fixtures" -- run --watch fds.slop
wait_for "a program with no server runs" "$limit" says "it exited with 0"
check "a program with no server has nothing of the watcher's open" test "$(sed -n '/^\[watch\]/!p' "$out" | head -n 1)" = "$expected_fds"
stop_watcher "that: nothing's left"

env_check=$work/env_check
mkdir -p "$env_check"
cat >"$env_check/env_check.slop" <<'EOF'
import std/http
import std/env
import std/io { stdout }

extern "stdlib.h" {
  fn system(command: string): i32
}

fn main(): Result<void> {
  print(env.get("SLOPPY_WATCH_SOCKET") ?? "no socket variable")
  let server = try http.bind("127.0.0.1", 0)
  print(env.get("SLOPPY_WATCH_SOCKET") ?? "gone")
  stdout.flush()
  let _ = system("echo $(ls /proc/self/fd)")
  server.stop()
  return Ok()
}
EOF
"$sloppy" build -o "$work/env_check_alone" "$env_check/env_check.slop" || exit 1
expected_fds=$("$work/env_check_alone" 2>/dev/null </dev/null | tail -n 1)
watch_in "$env_check" -- run --watch env_check.slop
wait_for "a server's run ends" "$limit" says "it exited with 0"
check "a server has the variable to start with" test "$(sed -n '/^\[watch\]/!p' "$out" | head -n 1 | grep -c '^[0-9]')" -eq 1
check "but what it starts after that doesn't" says '^gone$'
check "nor anything of the watcher's open: $(sed -n '/^\[watch\]/!p' "$out" | sed -n 3p)" test "$(sed -n '/^\[watch\]/!p' "$out" | sed -n 3p)" = "$expected_fds"
stop_watcher "that: nothing's left"
printf 'import std/env\nfn main() {\n  print(env.get("SLOPPY_WATCH_SOCKET") ?? "no socket variable")\n}\n' >"$env_check/env_check.slop"
watch_in "$env_check" -- run --watch env_check.slop
wait_for "a program with no server isn't told about a socket" "$limit" says '^no socket variable$'
stop_watcher "that: nothing's left"

# What the same address means inside a run: taken while it's held, and free once it's closed.
address=$work/address
mkdir -p "$address"
cat >"$address/address.slop" <<'EOF'
import std/http
import std/io { stdout }

fn main(): Result<void> {
  let first = try http.bind("127.0.0.1", 0)
  print("port ${first.port}")
  match http.bind("127.0.0.1", first.port) {
    Ok(_) => print("bound twice")
    Err(e) => print("${e}")
  }
  let other = try http.bind("127.0.0.1", 0)
  if other.port == first.port { print("the same port for two asking for 0") }
  first.stop()
  http.app().serve(first)
  let again = try http.bind("127.0.0.1", first.port)
  print("bound again")
  stdout.flush()
  http.app().get("/", req => "again").serve(again)
  return Ok()
}
EOF
watch_in "$address" -- run --watch address.slop
wait_for "binding what's still bound is the usual error" "$limit" says "Address already in use"
check "two asking for port 0 get a port each" count_is 'the same port' -eq 0
wait_for "and it's free once it's closed" "$limit" says '^bound again$'
find_port
wait_for "and that serves" 10 serves again
stop_watcher "that: nothing's left"

# A socket the next run doesn't ask for, or with nothing to answer it.
write_later() { printf 'import std/io { stdout }\nimport std/http\nfn main(): Result<void> {\n  let server = try http.bind("127.0.0.1", 0)\n  print("port ${server.port}")\n  stdout.flush()\n  http.app().get("/", req => "%s").serve(server)\n  return Ok()\n}\n' "$1" >"$address/address.slop"; }
write_later serving
watch_in "$address" -- run --watch address.slop
wait_for "a server" "$limit" find_port
wait_for "serves" "$limit" serves serving
printf 'import std/io { stdout }\nimport std/http\nfn main() {\n  print("${http.cores() > 0}")\n  stdout.flush()\n  sleep(Duration.seconds(100))\n}\n' >"$address/address.slop"
wait_for "that stops being one" "$limit" says '^true$'
wait_for "its socket isn't kept for ever, with nobody to answer" 15 refuses
write_later "serving again"
wait_for "and it can go back to being one" "$limit" count_is '^port ' -eq 2
port=$(sed -n 's/^port //p' "$out" | tail -n 1)
wait_for "which serves" "$limit" serves "serving again"
printf 'import std/io { stdout }\nfn main() {\n  print("not a server at all")\n  stdout.flush()\n  sleep(Duration.seconds(100))\n}\n' >"$address/address.slop"
wait_for "that stops using http at all" "$limit" says '^not a server at all$'
wait_for "and it's the same" 15 refuses
write_later "exits"
wait_for "a server again" "$limit" count_is '^port ' -eq 3
port=$(sed -n 's/^port //p' "$out" | tail -n 1)
wait_for "serving" "$limit" serves exits
kill -TERM "$(program_pid)"
wait_for "that ends by itself: it says so" 10 says "it exited with 0"
wait_for "and nothing's listening, rather than clients waiting with nothing to answer them" 10 refuses
write_later "crashes"
wait_for "a server again" "$limit" count_is '^port ' -eq 4
port=$(sed -n 's/^port //p' "$out" | tail -n 1)
wait_for "serving" "$limit" serves crashes
kill -KILL "$(program_pid)"
wait_for "that dies with no chance to say anything: it says so" 10 says "it was ended by signal 9"
wait_for "and nothing's listening for that either" 10 refuses
stop_watcher "that: nothing's left"

load_project=$work/load
mkdir -p "$load_project"
write_load() { # version, then what `bind` is asked after the port, and a line of code to come before it
    cat >"$load_project/load.slop" <<EOF
import std/http
import std/io { stdout }

fn main(): Result<void> {
  let server = try http.bind("127.0.0.1", 0${2:-})
  print("port \${server.port}")
  stdout.flush()
  http.app().get("/", req => "$1").serve(server)
  return Ok()
}
EOF
}
across_restarts() { # what to call it, what `bind` gets, what `hammer` gets. Has to have nothing fail, over real restarts.
    local what=$1 bind_with=$2 mode=${3:-} result version
    write_load L0 "$bind_with"
    watch_in "$load_project" -- run --watch load.slop
    within "$limit" find_port
    within "$limit" serves L0 || fail "$what: never served"
    rm -f "$work/stop"
    "$hammer" "$port" 8 "$work/stop" $mode >"$work/hammered" &
    local load=$!
    for version in L1 L2 L3 L4 L5 L6; do
        write_load "$version" "$bind_with"
        within "$limit" serves "$version" || fail "$what: never got to $version: $(tail -3 "$out")"
    done
    : >"$work/stop"
    wait "$load"
    result=$(cat "$work/hammered")
    echo "  $what: $result"
    check "$what: nothing was refused, reset or cut short" grep -q ' refused 0 reset 0 short 0 ' "$work/hammered"
    check "$what: and it was really going, on each version" grep -q 'L0,L1,L2,L3,L4,L5,L6\|L1,L2,L3,L4,L5,L6' "$work/hammered"
    stop_watcher "$what: nothing's left"
}
across_restarts "a new connection for each request" ""
across_restarts "connections that are kept" "" keep
across_restarts "4 workers" ", workers: 4"
across_restarts "4 workers, connections that are kept" ", workers: 4" keep

# A number of workers can change, and that's the same socket.
write_load W1 ", workers: 3"
watch_in "$load_project" -- run --watch load.slop
within "$limit" find_port
within "$limit" serves W1
rm -f "$work/stop"
"$hammer" "$port" 8 "$work/stop" >"$work/hammered" &
load=$!
write_load W2 ""
wait_for "from 3 workers to none" "$limit" serves W2
write_load W3 ", workers: 2"
wait_for "from none to 2 workers" "$limit" serves W3
: >"$work/stop"
wait "$load"
echo "  changing workers: $(cat "$work/hammered")"
check "changing how many workers: nothing was refused, reset or cut short" grep -q ' refused 0 reset 0 short 0 ' "$work/hammered"
wait_for "with 2 workers there are 2 of them" 10 workers_are 2
kill -KILL "$(children_of "$(program_pid)" | cut -d' ' -f1)"
wait_for "a worker that's killed is still replaced, on the same socket" 10 serves W3
stop_watcher "with workers: nothing's left"

# The negative control. The same load across what a restart is without this, or nothing above means anything.
cat >"$load_project/load.slop" <<'EOF'
import std/http
import std/io { stdout }

fn main(args: List<string>): Result<void> {
  let server = try http.bind("127.0.0.1", args[0].toInt() ?? 0)
  print("port ${server.port}")
  stdout.flush()
  http.app().get("/", req => "plain").serve(server)
  return Ok()
}
EOF
"$sloppy" build -o "$work/load_plain" "$load_project/load.slop" || exit 1
: >"$out"
"$work/load_plain" 0 >"$out" 2>&1 &
plain=$!
within 10 find_port
rm -f "$work/stop"
"$hammer" "$port" 8 "$work/stop" >"$work/hammered" &
load=$!
for _ in 1 2 3 4 5 6; do
    kill -TERM "$plain"
    wait "$plain" 2>/dev/null
    "$work/load_plain" "$port" >/dev/null 2>&1 &
    plain=$!
    within 10 serves plain
done
: >"$work/stop"
wait "$load"
kill -KILL "$plain" 2>/dev/null
wait "$plain" 2>/dev/null
echo "  without a watcher, 6 restarts: $(cat "$work/hammered")"
if grep -q ' refused 0 reset 0 short 0 ' "$work/hammered"; then fail "negative control: a restart with no watcher should be seen failing"; else pass "negative control: a restart with no watcher is seen failing"; fi

if pkg-config --exists openssl && command -v openssl >/dev/null; then
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout "$work/key.pem" -out "$work/cert.pem" -days 2 -subj /CN=localhost 2>/dev/null
    write_tls() { # version, workers
        cat >"$load_project/load.slop" <<EOF
import std/http
import std/io { stdout }

fn main(): Result<void> {
  let server = try http.bind("127.0.0.1", 0, workers: $2, tls: http.tlsFiles("$work/cert.pem", "$work/key.pem"))
  print("port \${server.port}")
  stdout.flush()
  http.app().get("/", req => "$1").serve(server)
  return Ok()
}
EOF
    }
    over_tls() { curl -sk -m 15 "https://127.0.0.1:$port/"; }
    serves_tls() { [ "$(over_tls)" = "$1" ]; }
    tls_loop() { # with a handshake each time, as often as curl can
        until [ -e "$work/stop" ]; do
            if over_tls >/dev/null; then echo ok >>"$work/tls_ok"; else echo "curl: $?" >>"$work/tls_failed"; fi
        done
    }
    for count in 1 3; do
        write_tls T0 "$count"
        watch_in "$load_project" -- run --watch load.slop
        within "$limit" find_port
        within "$limit" serves_tls T0 || fail "TLS: never served: $(tail -3 "$out")"
        rm -f "$work/stop" "$work/tls_ok" "$work/tls_failed"
        loops=()
        for _ in 1 2 3 4; do
            tls_loop &
            loops+=("$!")
        done
        for version in T1 T2 T3 T4 T5 T6; do
            write_tls "$version" "$count"
            within "$limit" serves_tls "$version" || fail "TLS: never got to $version: $(tail -3 "$out")"
        done
        : >"$work/stop"
        wait "${loops[@]}"
        echo "  TLS, $count worker(s): $(wc -l <"$work/tls_ok") ok, $(cat "$work/tls_failed" 2>/dev/null | wc -l) failed $(sort "$work/tls_failed" 2>/dev/null | uniq -c | tr '\n' ' ')"
        check "TLS with $count worker(s): a handshake each time, across restarts, and no failures" test ! -e "$work/tls_failed"
        stop_watcher "TLS with $count worker(s): nothing's left"
    done
else
    skip "watch: TLS, as there's no OpenSSL here"
fi

tests_at=$work/tests
mkdir -p "$tests_at"
write_test() { printf 'test "the first" {\n  assert %s\n}\n\ntest "the second" {\n  assert 2 == 2\n}\n' "$1" >"$tests_at/some_test.slop"; }
write_test "1 == 1"
watch_in "$tests_at" -- test --watch some_test.slop
wait_for "test --watch: they run" "$limit" says "2 passed, 0 failed"
wait_for "test --watch: and it says they passed" "$limit" says "that passed. Waiting for a change."
check "test --watch: and it's still there" is_running "$watcher"
write_test "1 == 2"
# After the first run, it's the tests an edit could have changed: tests/select has the rest of that.
wait_for "test --watch: the one that was edited runs again" "$limit" says "0 passed, 1 failed"
check "test --watch: and the other is left, which is said" says "1 of 2 tests are as they were"
wait_for "test --watch: and it says they failed" "$limit" says "that failed. Waiting for a change."
printf 'test "the first" {\n' >"$tests_at/some_test.slop"
wait_for "test --watch: code that doesn't compile is shown" "$limit" says "error:"
write_test "3 == 3"
wait_for "test --watch: and fixing that runs it" "$limit" says "1 passed, 0 failed"
stop_watcher "test --watch: nothing's left"

watch_in "$tests_at" -- test --watch --only second some_test.slop
wait_for "test --watch --only: it's only those" "$limit" says "1 passed, 0 failed"
write_test "4 == 5"
wait_for "test --watch --only: an edit to a test it left out runs nothing" "$limit" says "1 of 1 tests are as they were"
check "test --watch --only: and what it left out still is" count_is 'FAILED\|1 failed' -eq 0
stop_watcher "test --watch --only: nothing's left"

hang_tests=$work/hang_tests
mkdir -p "$hang_tests"
cp "$fixtures/hang_test.slop" "$fixtures/support.c" "$fixtures/support.h" "$hang_tests/"
rm -f "$work/ready"
watch_in "$hang_tests" PROC_READY="$work/ready" PROC_CHILD="sleep 1000" -- test --watch --timeout 1 hang_test.slop
wait_for "test --watch --timeout: a test that hangs is stopped" "$limit" says "didn't finish in 1 second"
wait_for "test --watch --timeout: and that counts as failing, and it waits" "$limit" says "that failed. Waiting for a change."
wait_for "test --watch --timeout: what it started has gone, leaving the watcher and its broker" 10 marks_are -eq 2
check "test --watch --timeout: the watcher hasn't" is_running "$watcher"
stop_watcher "test --watch --timeout: nothing's left"

rm -f "$work/ready"
# `exec`, as what's left is counted below, and a shell that doesn't become its last command, which dash doesn't, is one more.
watch_in "$hang_tests" PROC_READY="$work/ready" PROC_CHILD="exec sleep 1000" -- test --watch hang_test.slop
within "$limit" is_ready
rm -f "$work/ready"
echo >>"$hang_tests/hang_test.slop"
wait_for "test --watch: an edit during a hang stops that" "$limit" says "so these are stopping, and starting again"
wait_for "test --watch: and they start again" "$limit" is_ready
wait_for "test --watch: with what was left from the first gone" 15 marks_are -le 7
kill -KILL "$watcher"
expect_clean "test --watch, SIGKILL to the watcher during a hang: nothing's left"
rm -f "$work/ready"
watch_in "$hang_tests" PROC_READY="$work/ready" PROC_CHILD="sleep 1000" -- test --watch hang_test.slop
within "$limit" is_ready
kill -INT "$watcher"
expect_clean "test --watch, SIGINT to the watcher during a hang: nothing's left"

tests_project=$work/tests_project
mkdir -p "$tests_project/one"
echo 'source: "."' >"$tests_project/sloppy.scoop"
printf 'test "in one" {\n  assert true\n}\n' >"$tests_project/one/one.slop"
watch_in "$tests_project" -- test --watch
wait_for "test --watch on a project: it runs" "$limit" says "1 passed, 0 failed, in 1 package"
mkdir -p "$tests_project/two/deep"
printf 'test "in two" {\n  assert true\n}\n' >"$tests_project/two/deep/two.slop"
wait_for "test --watch on a project: a new package counts, a directory or two down" "$limit" says "1 passed, 0 failed, in 2 packages"
printf 'test "in two" {\n  assert false\n}\n' >"$tests_project/two/deep/two.slop"
wait_for "test --watch on a project: and an edit to it" "$limit" says "0 passed, 1 failed, in 2 packages"
stop_watcher "test --watch on a project: nothing's left"

# Stuck in the first package, with an edit to one it hasn't reached.
mkdir -p "$tests_project/a"
cp "$fixtures/hang_test.slop" "$fixtures/support.c" "$fixtures/support.h" "$tests_project/a/"
rm -f "$work/ready"
watch_in "$tests_project" PROC_READY="$work/ready" -- test --watch
wait_for "test --watch on a project: stuck on the first package" "$limit" is_ready
printf 'test "in one" {\n  assert 1 == 1\n}\n' >"$tests_project/one/one.slop"
wait_for "test --watch on a project: an edit to a later package stops that" "$limit" says "one/one.slop changed, so these are stopping"
stop_watcher "that: nothing's left"

"$sloppy" run --watch >/dev/null 2>&1
check "run --watch needs something to run" test "$?" -eq 2
"$sloppy" test --watch --machine "$tests_at/some_test.slop" >/dev/null 2>&1
check "--watch isn't for an editor's --machine" test "$?" -eq 2
"$sloppy" build --watch "$tests_at/some_test.slop" >/dev/null 2>&1
check "--watch is for run and test" test "$?" -eq 2

terminal_project=$work/terminal
mkdir -p "$terminal_project"
keys=$work/keys
in_terminal() { # settings, then what to run. Keys are written to a FIFO, which `script` types into the terminal.
    new_case
    rm -f "$keys"
    mkfifo "$keys"
    : >"$out"
    # shellcheck disable=SC2016
    script -qefc "cd $terminal_project && exec env --default-signal=INT PROCESS_CASE=$case_mark $1 $sloppy $2" "$out" <"$keys" >/dev/null 2>&1 &
    watcher=$!
    disown "$watcher"
    exec 9>"$keys"
}
type_keys() { printf "$1" >&9; }
done_with_terminal() {
    exec 9>&-
    kill -KILL "$watcher" 2>/dev/null # `script`, if it's stayed, which has no mark
}
cat >"$terminal_project/terminal.slop" <<'EOF'
import std/io { stdin, stdout }

fn main() {
  print("first ready")
  stdout.flush()
  while let line = stdin.readLine() {
    print("got ${line}")
    stdout.flush()
  }
}
EOF
in_terminal "" "run --watch terminal.slop"
wait_for "with a terminal: it runs" "$limit" says "first ready"
type_keys 'typed\n'
wait_for "with a terminal: the program can read it" 10 says "got typed"
sed -i 's/first/second/' "$terminal_project/terminal.slop"
wait_for "with a terminal: it's restarted" "$limit" says "second ready"
type_keys 'again\n'
wait_for "with a terminal: and the next one can too" 10 says "got again"
# Ctrl-Z goes to the program, and something has to give the terminal back.
type_keys '\032'
stopped_watcher() { ! not_stopped "$(watcher_in_terminal)" 2>/dev/null; }
watcher_in_terminal() { # the only one it started: `script` makes a session for it, and it's what's leading that
    local pid
    for pid in $(marked "$case_mark"); do
        [ "$(ps -o sid= -p "$pid" | tr -d ' ')" != "$pid" ] || echo "$pid"
    done
}
wait_for "with a terminal: Ctrl-Z stops the watcher too" 10 stopped_watcher
stopped=$(watcher_in_terminal)
# `script` stops itself when what it's running does, and it has to be going to pass on what's typed.
kill -CONT "$watcher" "$stopped"
within 10 not_stopped "$stopped"
type_keys 'resumed\n'
wait_for "with a terminal: and continuing it continues the program" 10 says "got resumed"
type_keys '\003'
expect_clean "with a terminal: Ctrl-C ends it all"
done_with_terminal

cat >"$terminal_project/terminal.slop" <<'EOF'
import std/http
import std/io { stdout }

fn main(): Result<void> {
  let server = try http.bind("127.0.0.1", 0)
  print("port ${server.port}")
  stdout.flush()
  http.app().get("/", req => "up").serve(server)
  print("stopped properly")
  stdout.flush()
  return Ok()
}
EOF
in_terminal "" "run --watch terminal.slop"
wait_for "a server in a terminal: it runs" "$limit" says "port "
port=$(sed -n 's/^port \([0-9]*\).*/\1/p' "$out" | head -n 1)
wait_for "a server in a terminal: it serves" 10 serves up
type_keys '\003'
expect_clean "a server in a terminal: Ctrl-C ends it all"
check "a server in a terminal: Ctrl-C lets it stop properly" says "stopped properly"
done_with_terminal

# Ctrl-C has already reached it. Being told again would be the second signal, and for workers, that means not waiting for what's in progress.
cat >"$terminal_project/terminal.slop" <<'EOF'
import std/http
import std/io { stdout }

fn main(): Result<void> {
  let server = try http.bind("127.0.0.1", 0, workers: 2)
  print("port ${server.port}")
  stdout.flush()
  http.app().get("/slow", req => {
    sleep(Duration.millis(500))
    return "finished"
  }).serve(server)
  return Ok()
}
EOF
in_terminal "" "run --watch terminal.slop"
wait_for "workers in a terminal: it runs" "$limit" says "port "
port=$(sed -n 's/^port \([0-9]*\).*/\1/p' "$out" | head -n 1)
body /slow >"$work/slow_answer" &
slow=$!
within 10 connected_to_port
sleep 0.1 # for it to be in the handler, which can't be seen
type_keys '\003'
wait "$slow"
check "workers in a terminal: what's in progress finishes after Ctrl-C" test "$(cat "$work/slow_answer")" = finished
expect_clean "workers in a terminal: Ctrl-C ends it all"
done_with_terminal

# Whatever a program did to the terminal doesn't carry on into the next one.
cat >"$terminal_project/terminal.slop" <<'EOF'
import std/io { stdout }

link "echo.c"

extern "echo.h" {
  fn echo_is_on(): bool
  fn echo_off()
}

fn main() {
  print("echo: ${echo_is_on()}")
  stdout.flush()
  echo_off()
}
EOF
printf '#include <stdbool.h>\nbool echo_is_on(void);\nvoid echo_off(void);\n' >"$terminal_project/echo.h"
printf '#include "echo.h"\n#include <termios.h>\nbool echo_is_on(void) { struct termios t; tcgetattr(0, &t); return (t.c_lflag & ECHO) != 0; }\nvoid echo_off(void) { struct termios t; tcgetattr(0, &t); t.c_lflag &= ~ECHO; tcsetattr(0, TCSANOW, &t); }\n' >"$terminal_project/echo.c"
in_terminal "" "run --watch terminal.slop"
wait_for "a program that turns off echo: it runs" "$limit" says "echo: true"
wait_for "and ends" "$limit" says "it exited with 0"
echo >>"$terminal_project/terminal.slop"
wait_for "and the next one finds it on" "$limit" count_is 'echo: true' -eq 2
wait_for "and it ends too, so nothing has the terminal but the watcher" "$limit" count_is 'it exited with 0' -eq 2
type_keys '\003'
expect_clean "that: Ctrl-C with nothing running ends it"
done_with_terminal

# Gooey needs SDL3, which GitHub's runners don't have, as Ubuntu 24.04 has no package of it.
if ! pkg-config --exists sdl3 sdl3-ttf wayland-client; then
    skip "a Gooey app under --watch: Gooey needs sdl3, sdl3-ttf and wayland-client, and pkg-config doesn't find them all here"
else
    gooey_project=$work/gooey
    mkdir -p "$gooey_project"
    cat >"$gooey_project/gooey.slop" <<'EOF'
import std/gooey.*
import std/io { stdout }

link "support.c"

extern "support.h" {
  fn proc_ready()
}

fn main() {
  print("version one")
  stdout.flush()
  proc_ready()
  runSurfaces(() => {
    Window("watched", width: 100, height: 100) {
      Text("running")
    }
  })
}
EOF
    cp "$fixtures/support.c" "$fixtures/support.h" "$gooey_project/"
    rm -f "$work/ready"
    watch_in "$gooey_project" SDL_VIDEODRIVER=dummy GOOEY_INERT=1 WAYLAND_DISPLAY= DISPLAY= PROC_READY="$work/ready" -- run --watch gooey.slop
    wait_for "a Gooey app, with no window: it runs" 300 is_ready
    wait_for "a Gooey app: it's running" 10 has_program
    before=$(program_pid)
    rm -f "$work/ready"
    sed -i 's/version one/version two/' "$gooey_project/gooey.slop"
    wait_for "a Gooey app: an edit restarts it" "$limit" says "version two"
    wait_for "a Gooey app: what it replaced has gone" 10 is_gone "$before"
    wait_for "a Gooey app: and what replaced it is running" 10 has_program
    stop_watcher "a Gooey app: nothing's left"
fi

# The default, and looking on a timer, which is what there is on macOS, or when the system won't watch that many.
for how in "" "looking on a timer"; do
    settings=()
    [ -n "$how" ] && settings=(SLOPPY_WATCH_POLL=1)
    solo_version=1
    write_solo "started" 0
    watch_in "$solo" "${settings[@]}" -- run --watch solo.slop
    wait_for "${how:-inotify}: it runs" "$limit" says '^started $'
    check_idle "${how:-inotify}: waiting for a change" "$watcher" 3 || fail "${how:-inotify}: waiting for a change costs something"
    write_solo "edited" 0
    wait_for "${how:-inotify}: an edit counts" "$limit" says '^edited $'
    sed 's/edited/renamed/' "$solo/solo.slop" >"$solo/.saving"
    mv "$solo/.saving" "$solo/solo.slop"
    wait_for "${how:-inotify}: renaming over it counts" "$limit" says '^renamed $'
    stop_watcher "${how:-inotify}: nothing's left"
done

big=$work/big
mkdir -p "$big/app"
echo 'source: "."' >"$big/sloppy.scoop"
for ((i = 0; i < 3000; i++)); do printf 'fn number%d(): int { return %d }\n' "$i" "$i" >"$big/app/n$i.slop"; done
printf 'import std/io { stdout }\nfn main() {\n  print("big one ${number2999()}")\n  stdout.flush()\n  sleep(Duration.seconds(100))\n}\n' >"$big/app/main.slop"
for how in "" "looking on a timer"; do
    settings=()
    [ -n "$how" ] && settings=(SLOPPY_WATCH_POLL=1)
    sed -i 's/big [a-z]*/big one/' "$big/app/main.slop"
    watch_in "$big" "${settings[@]}" -- run --watch app
    wait_for "3,000 files, ${how:-inotify}: it runs" 300 says '^big one 2999$'
    check_idle "3,000 files, ${how:-inotify}: waiting for a change" "$watcher" 5 || fail "3,000 files, ${how:-inotify}: waiting for a change costs something"
    printf 'fn number2999(): int { return 3 }\n' >"$big/app/n2999.slop"
    wait_for "3,000 files, ${how:-inotify}: an edit to the last of them counts" 300 says '^big one 3$'
    grep 'rebuilt in' "$out" | sed 's/^/  /'
    printf 'fn number2999(): int { return 2999 }\n' >"$big/app/n2999.slop"
    stop_watcher "3,000 files, ${how:-inotify}: nothing's left"
done

echo "$failures failed in tests/watch"
finish_tests
