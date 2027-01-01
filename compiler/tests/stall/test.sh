#!/usr/bin/env bash
# A database call, a connect, a read of stdin or of a time zone's file parks the task that made it and no other. Each program here has one task doing something that takes
# most of a second while another ticks every 2 ms and says how long it was ever kept waiting, under ASan and UBSan with leak checks. Left alone that's a few ms, and held up
# it's 600 ms or more, as it was before any of these gave way, so the limit of 200 ms is well clear of both. tests/sql/stall.slop does the same with a real PostgreSQL, under
# test_sql.sh. Then what does hold the thread, and what the watchdog says about it.
set -u
guard_seconds=300
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
work=$PWD/build/stall_test
rm -rf "$work"
mkdir -p "$work"
export SLOPPY_CHECK_LEAKS=1

test_area="stall"

# Every line a program prints is a check, and so is its having ended well with nothing for a sanitizer to say.
said() { # what to call it, then the files it wrote to stdout and stderr, then its exit code
    local line
    while IFS= read -r line; do
        case $line in
        "ok "*) pass "${line#ok }" ;;
        "FAILED "*) fail "${line#FAILED }" ;;
        *) fail "$1 said \`$line\`" ;;
        esac
    done <"$2"
    if [ "$4" -eq 0 ] && [ ! -s "$3" ] && [ -s "$2" ]; then
        pass "$1 ended well"
    else
        fail "$1: exit $4"
        sed -n 1,40p "$3"
    fi
}

if pkg-config --exists sqlite3; then
    build/sloppy build --sanitize -o "$work/sqlite" tests/stall/sqlite.slop || exit 1
    "$work/sqlite" "$work/notes.db" >"$work/sqlite.out" 2>"$work/sqlite.err"
    said "SQLite" "$work/sqlite.out" "$work/sqlite.err" $?
else
    skip "SQLite: pkg-config can't find sqlite3"
fi

build/sloppy build --sanitize -o "$work/stdin" tests/stall/stdin.slop || exit 1
{
    sleep 0.6
    echo first
    sleep 0.6
    echo second
    sleep 0.6
    printf 'third\nand no line break'
} | "$work/stdin" >"$work/stdin.out" 2>"$work/stdin.err"
said "stdin" "$work/stdin.out" "$work/stdin.err" "${PIPESTATUS[1]}"
# What isn't a pipe is read where it is: a file, which the reactor won't take, and nothing at all.
printf 'first\nsecond\nthird\nand no line break' >"$work/lines"
is "a file is read to its end" "ok and that's the end" "$("$work/stdin" <"$work/lines" 2>&1 | tail -1)"
is "and nothing is the end straight away" "ok and that's the end" "$("$work/stdin" </dev/null 2>&1 | tail -1)"
# A file that's more than one read, which is made a piece at a time, and gives the others their turn between.
head -c 3000000 /dev/zero | tr '\0' 'x' >"$work/long"
echo >>"$work/long"
build/sloppy build --sanitize -o "$work/stdin_file" tests/stall/stdin_file.slop || exit 1
"$work/stdin_file" <"$work/long" >"$work/stdin_file.out" 2>"$work/stdin_file.err"
said "stdin from a file" "$work/stdin_file.out" "$work/stdin_file.err" $?

# The FIFO can only be opened once something writes to it, which is what a slow disk or a network mount would look like.
mkdir -p "$work/zones/Slow"
mkfifo "$work/zones/Slow/Zone"
build/sloppy build --sanitize -o "$work/zone" tests/stall/zone.slop || exit 1
{
    sleep 0.6
    cat /usr/share/zoneinfo/Europe/Oslo >"$work/zones/Slow/Zone"
} &
writer=$!
TZDIR=$work/zones "$work/zone" >"$work/zone.out" 2>"$work/zone.err"
said "a time zone" "$work/zone.out" "$work/zone.err" $?
wait "$writer"

# As much C that waits as the pool starts with threads, and more: it grows, up to as many threads as there are CPUs, so there have to be more of those than calls. They're
# counted as the runtime counts them: the ones this may run on, or fewer under a quota on its cgroup or one above it, as in a container started with --cpus.
cpus=$(nproc)
group=$(sed -n 's/^0:://p' /proc/self/cgroup)
while :; do
    if [ -r "/sys/fs/cgroup${group%/}/cpu.max" ] && read -r quota period <"/sys/fs/cgroup${group%/}/cpu.max" && [ "$quota" != max ] && [ $(((quota + period - 1) / period)) -lt "$cpus" ]; then
        cpus=$(((quota + period - 1) / period))
    fi
    [ -n "$group" ] && [ "$group" != / ] || break
    group=${group%/*}
done
if [ "$cpus" -ge 6 ]; then
    build/sloppy build --sanitize -o "$work/pool" tests/stall/pool.slop || exit 1
    for calls in 4 5; do
        "$work/pool" $calls >"$work/pool.out" 2>"$work/pool.err"
        said "the blocking pool with $calls calls" "$work/pool.out" "$work/pool.err" $?
    done
else
    skip "the blocking pool growing: it needs 6 CPUs, and has $cpus"
fi

# The watchdog. Each of these has a task that wants to run every 5 ms, apart from `alone`.
build/sloppy build --sanitize -o "$work/watchdog" tests/stall/watchdog.slop || exit 1
SLOPPY_WATCHDOG_MS=300 "$work/watchdog" busy >"$work/busy.out" 2>"$work/busy.err"
is "a task that holds its thread ends" "done" "$(cat "$work/busy.out")"
check "and the watchdog says which, where it started and for how long" grep -q "^sloppy: a task started at .*watchdog.slop:34 has held the main thread for 0\.[3-9] s without giving way" "$work/busy.err"
check "and when it's back" grep -q "^sloppy: the main thread is back, after [01]\.[0-9] s\.$" "$work/busy.err"
check "and that it isn't waiting on the system" grep -q "so nothing else there has run\. It isn't waiting on the system, so it's a loop that never waits: \`sloppy debug --pid [0-9]*\` shows where\." "$work/busy.err"
# C that waits in `read` and isn't marked `blocking`: the watchdog names the call and the descriptor, from /proc.
SLOPPY_WATCHDOG_MS=300 "$work/watchdog" held >"$work/held.out" 2>"$work/held.err"
held_fd=$(head -1 "$work/held.out")
is "held: it ends" "done" "$(tail -1 "$work/held.out")"
check "held: the watchdog names the call it's waiting in" grep -q "^sloppy: a task started at .*watchdog.slop:34 has held the main thread for 0\.[3-9] s without giving way, so nothing else there has run\. It's waiting in \`read($held_fd)\`, so it's C that blocks and isn't marked \`blocking\`: \`sloppy debug --pid [0-9]*\` shows where\." "$work/held.err"
for quiet in alone blocking; do
    SLOPPY_WATCHDOG_MS=300 "$work/watchdog" "$quiet" >"$work/$quiet.out" 2>"$work/$quiet.err"
    is "$quiet: it ends" "done" "$(cat "$work/$quiet.out")"
    is "$quiet: and the watchdog says nothing" "" "$(cat "$work/$quiet.err")"
done
SLOPPY_WATCHDOG_MS=off "$work/watchdog" busy >"$work/off.out" 2>"$work/off.err"
is "with SLOPPY_WATCHDOG_MS=off it says nothing" "" "$(cat "$work/off.err")"
# Stopped for 1.5 s while it holds the thread, as a debugger stops it, which is no task's doing.
SLOPPY_WATCHDOG_MS=1000 "$work/watchdog" paused "$work/spinning" >"$work/paused.out" 2>"$work/paused.err" &
paused=$!
for _ in $(seq 100); do
    [ -e "$work/spinning" ] && break
    sleep 0.05
done
sleep 0.4 # so that the watchdog has seen it run, as it doesn't count what came before that
kill -STOP "$paused"
sleep 1.5
kill -CONT "$paused"
wait "$paused"
is "paused: it ends" "done" "$(cat "$work/paused.out")"
is "paused: and time it was stopped isn't counted" "" "$(cat "$work/paused.err")"

if pkg-config --exists libpq; then
    build/sloppy build --sanitize -o "$work/connect" tests/stall/connect.slop || exit 1
    "$work/connect" >"$work/connect.out" 2>"$work/connect.err"
    said "connecting" "$work/connect.out" "$work/connect.err" $?
else
    skip "connecting to PostgreSQL: pkg-config can't find libpq"
fi
finish_tests
