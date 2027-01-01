#!/usr/bin/env bash
# Kills `sloppy` and what it starts, in every way that can happen, and looks for what's left. A process belongs to a case if PROCESS_CASE in its environment
# says so, and nothing is found or stopped any other way.
set -u
guard_seconds=1200
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
if [ "$(uname)" != Linux ]; then
    skip_all "tests/processes: this looks in /proc"
fi
sloppy=$PWD/build/sloppy
work=$PWD/build/processes
rm -rf "$work"
mkdir -p "$work"
fixtures=$PWD/tests/processes
# Gooey needs a real compile only once, and none of this should fall over because of a long one.
compile_limit=300

test_area="processes"

cases=0
case_mark=
started=
new_case() {
    cases=$((cases + 1))
    case_mark="$$-$cases"
    rm -f "$work/ready" "$work/child" "$work/ready.group"
}
marked() { # a case: the processes it has left, by exact number
    # One `grep` for all of them, as one each is a program for every process on the machine, each time this is asked.
    local file pid files=(/proc/[0-9]*/environ)
    grep -lzx "PROCESS_CASE=$1" "${files[@]}" 2>/dev/null | while read -r file; do
        pid=${file#/proc/}
        echo "${pid%/environ}"
    done
}
kill_marked() { # a case. Never by name: only what this test started has its mark.
    local pid
    for pid in $(marked "$1"); do kill -KILL "$pid" 2>/dev/null; done
}
clean_up() {
    local i
    for ((i = 1; i <= cases; i++)); do kill_marked "$$-$i"; done
}
trap clean_up EXIT

# SIGINT is ignored by what a script starts in the background, and it's put back here so the signal means what it does at a terminal.
start() { # the rest of the environment and a command, up to `--`
    new_case
    local settings=()
    while [ "$1" != -- ]; do
        settings+=("$1")
        shift
    done
    shift
    env --default-signal=INT PROCESS_CASE="$case_mark" PROC_READY="$work/ready" "${settings[@]}" "$@" >"$work/out" 2>&1 </dev/null &
    started=$!
    disown "$started" # bash says something about each one that's killed, and nothing here wants its exit code
}
is_ready() {
    local waited=0
    until [ -e "$work/ready" ]; do
        kill -0 "$started" 2>/dev/null || return 1
        waited=$((waited + 1))
        [ "$waited" -lt $((compile_limit * 20)) ] || return 1
        sleep 0.05
    done
}
# "ready" is written once the child has been forked, and a loaded machine can take a while to get the child itself going. One that has to have set something up
# says so with `: >$work/child`.
child_is_ready() {
    local waited=0
    until [ -e "$work/child" ]; do
        waited=$((waited + 1))
        [ "$waited" -lt 600 ] || return 1
        sleep 0.05
    done
}
nothing_left_within() { # seconds, for the case that's running
    local until_ms=$(($(date +%s%3N) + $1 * 1000))
    until [ -z "$(marked "$case_mark")" ]; do
        [ "$(date +%s%3N)" -lt "$until_ms" ] || return 1
        sleep 0.02
    done
}
describe_left() {
    local pid
    for pid in $(marked "$case_mark"); do
        echo "  left: $pid, ppid $(awk '/^PPid/ { print $2 }' "/proc/$pid/status" 2>/dev/null), $(tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null | cut -c1-100)"
        # Which signals it blocks, ignores and catches, as one that never went may never have been told, or may have been told while it couldn't hear.
        echo "    $(awk '/^(State|SigBlk|SigIgn|SigCgt):/ { printf "%s %s  ", $1, $2 }' "/proc/$pid/status" 2>/dev/null)"
    done
}
# It has to get as far as being stuck, which is what's being tested, before it's told anything.
expect_clean() { # what's being checked
    if nothing_left_within 5; then
        pass "$1"
    else
        fail "$1"
        describe_left
        kill_marked "$case_mark"
    fi
    wait "$started" 2>/dev/null
}
killed_mid_run() { # what, the signal, the rest of the environment, `--` and the command
    local what=$1 signal=$2
    shift 2
    start "$@"
    if ! is_ready || { [ -n "${group_too:-}" ] && ! group_is_ready; }; then
        fail "$what: it never got as far as being stuck: $(tail -3 "$work/out")"
        kill_marked "$case_mark"
        return
    fi
    sleep 0.05
    kill "-$signal" "$started"
    expect_clean "$what"
}
# A child started with a group is ready, and has written $PROC_READY, before `process.start` has started the guard that's in the group with it, which
# is what's tested. The program writes $PROC_READY.group once `start` has returned.
group_is_ready() {
    local waited=0
    until [ -s "$work/ready.group" ]; do
        kill -0 "$started" 2>/dev/null || return 1
        waited=$((waited + 1))
        [ "$waited" -lt 600 ] || return 1
        sleep 0.05
    done
}

# A negative control. What left the session and has nothing to do with sloppy any more has to be found, or nothing below means anything.
start PROC_CHILD=": >$work/child; exec sleep 1000" PROC_ESCAPE=1 -- "$sloppy" test "$fixtures/hang_test.slop"
is_ready
child_is_ready # and so it has left the session, which is what lets it outlive the guard
kill -KILL "$started"
wait "$started" 2>/dev/null
sleep 0.1
if [ -n "$(marked "$case_mark")" ]; then pass "negative control: a survivor is found"; else fail "negative control: a survivor wasn't found, so this test can't see any"; fi
kill_marked "$case_mark"
check "negative control: and it's stopped by number" nothing_left_within 2

for signal in KILL TERM INT HUP; do
    killed_mid_run "run, SIG$signal to sloppy: the program goes" "$signal" -- "$sloppy" run "$fixtures/hang.slop"
done

start -- "$sloppy" run "$fixtures/hang.slop"
is_ready
check "run: the program is what's running, with no sloppy above it" test "$(readlink "/proc/$started/exe")" != "$sloppy"
kill -KILL "$started"
expect_clean "run: and it goes when it's killed"

start -- timeout -k 1 1 "$sloppy" run "$fixtures/hang.slop"
is_ready
expect_clean "run: under timeout, as the mutation runs were"

"$sloppy" run "$fixtures/hang.slop" exit-3
check "run: its exit code is the program's" test "$?" -eq 3
{ "$sloppy" run "$fixtures/hang.slop" abort; } 2>/dev/null
check "run: a program dying of a signal looks like that" test "$?" -eq 134
check "run: \$SLOPPY says what ran it" test "$(env -u SLOPPY "$sloppy" run "$fixtures/hang.slop" sloppy)" = "$sloppy"
check "run: \$SLOPPY is left alone if it's set" test "$(SLOPPY=mine "$sloppy" run "$fixtures/hang.slop" sloppy)" = mine
"$sloppy" build -o "$work/fds" "$fixtures/fds.slop"
check "run: nothing of sloppy's stays open in the program" test "$("$sloppy" run "$fixtures/fds.slop")" = "$("$work/fds")"

for signal in KILL TERM INT HUP; do
    killed_mid_run "test, SIG$signal to sloppy: the test goes" "$signal" -- "$sloppy" test "$fixtures/hang_test.slop"
    killed_mid_run "test, SIG$signal to sloppy: and what it started" "$signal" PROC_CHILD="sleep 1000" -- "$sloppy" test "$fixtures/hang_test.slop"
    killed_mid_run "test, SIG$signal to sloppy: and what that started" "$signal" PROC_CHILD="sleep 1000 & sleep 1000 & wait" -- "$sloppy" test "$fixtures/hang_test.slop"
done
killed_mid_run "test, a test that ignores SIGTERM: stopped anyway" TERM PROC_IGNORE_TERM=1 PROC_CHILD="trap '' TERM; sleep 1000" -- "$sloppy" test "$fixtures/hang_test.slop"

start -- timeout -k 1 1 "$sloppy" test "$fixtures/hang_test.slop"
is_ready
expect_clean "test: under timeout, as the mutation runs were"

timed() { # seconds it may take, then a command. Sets `code` and leaves what it said in out.
    local most=$1 from_ms
    shift
    new_case
    from_ms=$(date +%s%3N)
    env PROCESS_CASE="$case_mark" PROC_READY="$work/ready" "$@" >"$work/out" 2>&1 </dev/null
    code=$?
    took_ms=$(($(date +%s%3N) - from_ms))
    if [ "$took_ms" -gt $((most * 1000)) ]; then fail "$* took $took_ms ms, and should have been done in $most s"; fi
}
says() { grep -q -- "$1" "$work/out" || { echo "  didn't say \"$1\":"; sed 's/^/  | /' "$work/out"; return 1; }; }

timed 60 "$sloppy" test --timeout 1 "$fixtures/hang_test.slop"
check "--timeout: it's a failure" test "$code" -eq 124
check "--timeout: it names what it was" says "hang_test.slop"
check "--timeout: and says how long it had" says "1 second"
check "--timeout: what finished first is still reported" says "this one's fine"
expect_clean "--timeout: nothing's left"

timed 60 env PROC_CHILD="sleep 1000" PROC_IGNORE_TERM=1 "$sloppy" test --timeout 1 "$fixtures/hang_test.slop"
check "--timeout, a test that ignores SIGTERM: still a failure" test "$code" -eq 124
expect_clean "--timeout, a test that ignores SIGTERM: nothing's left"

"$sloppy" test --timeout x "$fixtures/hang_test.slop" >/dev/null 2>&1
check "--timeout has to be a number" test "$?" -eq 2
"$sloppy" run --timeout 1 "$fixtures/hang.slop" exit-3 >/dev/null 2>&1
check "--timeout is only for test" test "$?" -eq 2

timed 60 env PROC_CHILD="sleep 1000" "$sloppy" test "$fixtures/leaves_a_child_test.slop"
check "a test passes and leaves something running: still passes" test "$code" -eq 0
expect_clean "a test passes and leaves something running: it goes"

# A background group would be stopped for reading the terminal, with nobody to start it again.
new_case
through_a_terminal() { timeout -k 1 60 script -qefc "env PROCESS_CASE=$case_mark $sloppy test $fixtures/leaves_a_child_test.slop" /dev/null </dev/null >/dev/null; }
check "a test reading a terminal isn't stopped by it" through_a_terminal
expect_clean "a test reading a terminal: nothing's left"

in_project() { # a script run from the project, as a project's tests are found from where they're run
    printf 'cd %q && exec %q test "$@"\n' "$fixtures/project" "$sloppy"
}
in_project >"$work/in_project.sh"
for signal in KILL TERM INT HUP; do
    killed_mid_run "project, SIG$signal to sloppy: everything goes" "$signal" PROC_CHILD="sleep 1000 & wait" -- bash "$work/in_project.sh"
done
killed_mid_run "project, a test that ignores SIGTERM: stopped anyway" TERM PROC_IGNORE_TERM=1 PROC_CHILD="trap '' TERM; sleep 1000" -- bash "$work/in_project.sh"

told_to_stop() { # the signal, then a command, with something to get as far as being stuck. Sets `code`, for what it says about itself.
    local signal=$1
    new_case
    env --default-signal=INT PROCESS_CASE="$case_mark" PROC_READY="$work/ready" "${@:2}" >"$work/out" 2>&1 </dev/null &
    started=$!
    is_ready
    [ -z "${child_too:-}" ] || child_is_ready
    sleep 0.05
    local churning=()
    if [ -n "${churn:-}" ]; then
        : >"$work/churn"
        for _ in 1 2 3 4; do
            while [ -e "$work/churn" ]; do /bin/true; done &
            churning+=($!)
        done
    fi
    kill "-$signal" "$started"
    wait "$started"
    code=$?
    rm -f "$work/churn"
    [ "${#churning[@]}" -eq 0 ] || wait "${churning[@]}"
}
told_to_stop TERM "$sloppy" test "$fixtures/hang_test.slop"
check "test, told to stop: exits as a signal would" test "$code" -eq 143
told_to_stop INT "$sloppy" test "$fixtures/hang_test.slop"
check "test, told to stop by Ctrl-C: exits as a signal would" test "$code" -eq 130
told_to_stop TERM bash "$work/in_project.sh"
check "project, told to stop: exits as a signal would" test "$code" -eq 143
check "project, told to stop: says what it had so far" says "this one never ends\|== .*hangs"
if grep -q then_fine "$work/out"; then fail "project, told to stop: it went on to the next package"; else pass "project, told to stop: it doesn't go on to the next package"; fi
expect_clean "project, told to stop: nothing's left"

# It's asked first: with SIGTERM to all of it, with time to finish, before anything is killed. The test itself ends at once, and what it started takes a
# moment over it, as a slow machine's shell might, and that still has to get done. Other processes come and go meanwhile, as on a busy machine, where looking
# through /proc for what's left once gave up at the first one to go, and so found nothing. With this churn that failed 17 times in 20, so it's done twice.
for round in 1 2; do
    rm -f "$work/told"
    churn=1 child_too=1 told_to_stop TERM PROC_CHILD="trap 'sleep 0.3; echo told >$work/told; exit' TERM; : >$work/child; sleep 1000 & wait" "$sloppy" test "$fixtures/hang_test.slop"
    check "test, told to stop: what it started gets to hear about it, $round" test -e "$work/told"
done

# The guard and the parent-death signal are each there for what the other can't do. A guard is found by being sloppy with the case's mark and not being the one that
# was started. It goes first, or it would see sloppy go and stop the test itself.
# `exec`, as a shell that doesn't become its last command, which dash doesn't, would be left beside the `sleep` that's looked for below.
start PROC_CHILD="exec sleep 1000" -- "$sloppy" test "$fixtures/hang_test.slop"
is_ready
guards=0 copies=
for pid in $(marked "$case_mark"); do
    if [ "$pid" != "$started" ] && [ "$(readlink "/proc/$pid/exe")" = "$sloppy" ]; then
        guards=$((guards + 1))
        # Started as `sloppy __guard`, and not a fork of the compiler, which with 4 KB pages took 15 ms for each thing it started.
        [ "$(tr '\0' '\n' <"/proc/$pid/cmdline" | sed -n 2p)" = __guard ] || copies="$copies $pid"
        kill -KILL "$pid"
    fi
done
check "test: its guard is a process of its own, and not a copy of the compiler" test "$guards" -ge 1 -a -z "$copies"
kill -KILL "$started"
# Only the test itself is known to go, since what it started in its group had only the guard. The signal is sent as sloppy dies, and a loaded machine can
# take a while to end the test and reap it.
only_sleep_left() {
    local pid
    for pid in $(marked "$case_mark"); do
        [ "$(cat "/proc/$pid/comm" 2>/dev/null)" = sleep ] || return 1
    done
}
only_sleep_left_within() { # seconds
    local until_ms=$(($(date +%s%3N) + $1 * 1000))
    until only_sleep_left; do
        [ "$(date +%s%3N)" -lt "$until_ms" ] || return 1
        sleep 0.02
    done
}
check "test, sloppy and its guard both killed: the test still goes, by the parent-death signal" only_sleep_left_within 5
kill_marked "$case_mark"

timed 120 bash "$work/in_project.sh" --timeout 1
check "project --timeout: it's a failure" test "$code" -eq 1
check "project --timeout: it names the package" says "hangs.*didn't finish\|didn't finish.*hangs"
check "project --timeout: the package before it ran" says "^== \(.*/\)\?fine$"
check "project --timeout: and the one after it" says "^== .*then_fine$"
check "project --timeout: it's counted" says "2 passed, 0 failed, in 3 packages, and 1 that didn't finish"
expect_clean "project --timeout: nothing's left"

timed 120 bash "$work/in_project.sh" --machine --timeout 1
check "project --timeout, for an editor: it's counted" says "$(printf '^summary\t2\t0\t3\t1$')"
expect_clean "project --timeout, for an editor: nothing's left"

# The C compiler a build runs to prepare what a program links of its own, support.c here, into a cache that has nothing of it. It has to be called
# `clang`, or the build says to name one that is.
mkdir -p "$work/hanging"
ln -sf "$fixtures/hanging_cc.sh" "$work/hanging/clang"
for signal in KILL TERM INT; do
    killed_mid_run "the C compiler, SIG$signal to sloppy: it goes, and what it started" "$signal" PROC_CLANG="$(command -v clang)" SLOPPY_CC="$work/hanging/clang" XDG_CACHE_HOME="$work/cc_$signal" -- "$sloppy" build -o "$work/not_built" "$fixtures/hang.slop"
done
# It's asked what it builds for before anything is compiled. A signal that ended a question used to only make the answer no, and the build went on to
# compile.
for signal in TERM INT; do
    killed_mid_run "the C compiler asked what it builds for, SIG$signal to sloppy: it goes, and what it started" "$signal" SLOPPY_CC="$work/hanging/clang" XDG_CACHE_HOME="$work/asked_$signal" -- "$sloppy" build -o "$work/not_built" "$fixtures/hang.slop"
    check "and nothing's built" test ! -e "$work/not_built"
done

# What a program starts with `process.start(group: true)`, and what that starts, goes with the program, however the program goes. A guard in the group
# sees to it: SIGTERM, then SIGKILL a second later.
"$sloppy" build -o "$work/groups" "$fixtures/groups.slop" || exit 1
start -- "$work/groups" alone
is_ready
sleep 0.1
kill -KILL "$started"
sleep 0.5
check "negative control: process.start without a group, the program killed: the grandchild stays" test -n "$(marked "$case_mark")"
kill_marked "$case_mark"
for signal in KILL TERM INT SEGV; do
    group_too=1 killed_mid_run "process.start with a group, SIG$signal to the program: the child goes, and what it started" "$signal" -- "$work/groups" group
done
group_too=1 killed_mid_run "process.start with a group, ignoring SIGTERM, SIGKILL to the program: they're killed after the grace" KILL -- "$work/groups" stubborn
# Under ThreadSanitizer, which has handlers of its own, nothing the child or the guard does may run one of them, as a copy of the program would print
# what it holds twice. ThreadSanitizer needs glibc, so a musl build has nothing to run this with.
if "$sloppy" build --tsan -o "$work/groups_tsan" tests/run/process_groups.slop 2>"$work/build.err"; then
    (cd tests/run && "$work/groups_tsan") >"$work/groups_tsan.out" 2>&1
    check "process groups under ThreadSanitizer: it says what it should, once" \
        diff "$work/groups_tsan.out" <(grep '^// expect: ' tests/run/process_groups.slop | sed 's|^// expect: ||')
fi

# The guard is a small `sh` in the group, and not a copy of the program, which would hold all its memory for as long as the child runs.
rm -f "$work/ready.group"
exec 7</dev/null # open across exec, as a descriptor this program didn't make can be, so the guard mustn't keep it
start PATH="$work/path:$PATH" -- "$work/groups" big
exec 7<&-
is_ready
for _ in $(seq 1 200); do
    [ -s "$work/ready.group" ] && break
    sleep 0.05
done
group=$(cat "$work/ready.group" 2>/dev/null)
guard_kb=$(ps -A -o pgid=,rss=,args= | awk -v g="$group" '$1 == g && /sloppy-guard/ { print $2 }')
check "process.start with a group: the guard is in the group when start returns" test -n "$guard_kb"
check "process.start with a group: the guard holds little, here ${guard_kb:-no} KB, while the program holds 300 MB" test "${guard_kb:-99999999}" -lt 20000
guard_pid=$(ps -A -o pgid=,pid=,args= | awk -v g="$group" '$1 == g && /sloppy-guard/ { print $2 }')
guard_fds=$(ls "/proc/$guard_pid/fd" 2>/dev/null | sort -n | tr '\n' ' ')
check "process.start with a group: the guard holds only its stdin, stdout and stderr, here ${guard_fds:-none}" test "$guard_fds" = "0 1 2 "
# Its `sleep` is looked for on the program's PATH first, as on NixOS there's none in /usr/bin or /bin.
check "process.start with a group: the guard looks for sleep on the program's PATH" grep -qz "^PATH=$work/path:" "/proc/$guard_pid/environ"
kill -KILL "$started"
expect_clean "process.start with a group, the program holding 300 MB killed: the child goes"
# It sends SIGTERM, waits a second, and ends with SIGKILL to the group, itself in it.
guard_gone() {
    local tries
    for tries in $(seq 1 100); do
        ps -A -o pgid= | grep -qx " *$group" || return 0
        sleep 0.05
    done
    ps -A -o pid=,pgid=,stat=,args= | awk -v g="$group" '$2 == g'
    return 1
}
check "and so does the guard, within 5 s" guard_gone

# Without /bin/sh there's no guard, and until the child has been waited for, `terminate` still reaches its group. A namespace of this user's own hides the
# shell by mounting /dev/null over it, which no other process sees.
"$sloppy" build -o "$work/noguard" "$fixtures/noguard.slop" || exit 1
# Some programs start others with SIGCHLD ignored, which stays so through exec, and then a child's exit code is thrown away as it ends.
env --ignore-signal=CHLD "$work/noguard" >"$work/noguard.out" 2>&1
check "started with SIGCHLD ignored: a child's exit code is still known" grep -qx "terminated: 143" "$work/noguard.out"
if unshare -rm true 2>/dev/null; then
    timeout 20 unshare -rm sh -c 'mount --bind /dev/null "$(readlink -f /bin/sh)" && exec "$@"' sh "$work/noguard" >"$work/noguard.out" 2>&1
    group=$(sed -n 's/^group //p' "$work/noguard.out")
    check "process.start with a group, no /bin/sh for a guard: terminate ends the child" grep -qx "terminated: 143" "$work/noguard.out"
    check "and what it started" guard_gone
    [ -n "$group" ] && kill -KILL -- "-$group" 2>/dev/null
    # Once the child has been waited for, its group's number can be another's, and with no guard holding it nothing more is sent there: `kill` and dropping
    # the `Child` leave what it started.
    timeout 20 unshare -rm sh -c 'mount --bind /dev/null "$(readlink -f /bin/sh)" && exec "$@"' sh "$work/noguard" waited >"$work/noguard.out" 2>&1
    group=$(sed -n 's/^group //p' "$work/noguard.out")
    check "process.start with a group, no /bin/sh, the child waited for: it had ended" grep -qx "waited for: 143" "$work/noguard.out"
    left_in_group() { [ -n "$group" ] && ps -A -o pgid=,args= | awk -v g="$group" '$1 == g && /sleep 1000/ { found = 1 } END { exit !found }'; }
    check "and then kill and dropping it send nothing to the group, so what it started is left" left_in_group
    [ -n "$group" ] && kill -KILL -- "-$group" 2>/dev/null
    check "which this stops" guard_gone
else
    skip "process.start with a group, no /bin/sh: this system doesn't let a user make a namespace"
fi


if ! pkg-config --exists sdl3; then
    skip "tests/processes: the rest is about what Gooey starts, and there's no SDL3 here"
    finish_tests
fi
gooey=$work/streams
"$sloppy" build -o "$gooey" "$fixtures/streams.slop" || exit 1
dummy=(SDL_VIDEODRIVER=dummy GOOEY_INERT=1 WAYLAND_DISPLAY= DISPLAY=)
for kind in stream command; do
    # SIGTERM only asks a window to close, and that's what `window/test.sh` checks.
    killed_mid_run "Gooey $kind, SIGKILL to the program: the command goes, and what it started" KILL "${dummy[@]}" -- "$gooey" "$kind"
    killed_mid_run "Gooey $kind, SIGSEGV to the program: the same" SEGV "${dummy[@]}" -- "$gooey" "$kind"
done
killed_mid_run "Gooey running sloppy test, SIGKILL to the program: everything under it goes" KILL "${dummy[@]}" PROC_CHILD="sleep 1000 & wait" -- "$gooey" these "$sloppy" test "$fixtures/hang_test.slop"
killed_mid_run "Gooey running a project's tests, SIGKILL to the program: everything under it goes" KILL "${dummy[@]}" PROC_CHILD="sleep 1000 & wait" -- "$gooey" these bash "$work/in_project.sh"
start "${dummy[@]}" -- "$gooey" daemonizes
is_ready
sleep 0.3
kill -KILL "$started"
sleep 0.5
left=$(marked "$case_mark")
check "a command that daemonizes, the program killed: what it left stays" test -n "$left"
kill_marked "$case_mark"

start "${dummy[@]}" -- "$gooey" detached
is_ready
sleep 0.2
kill -KILL "$started"
sleep 0.3
left=$(marked "$case_mark")
check "startDetached, the program killed: what it started stays" test -n "$left"
for pid in $left; do
    check "startDetached: in a session of its own" test "$(ps -o sid= -p "$pid")" != "$(ps -o sid= -p $$)"
done
kill_marked "$case_mark"
check "startDetached: and it stops when it's stopped" nothing_left_within 2

. tests/idle.sh
new_case
env PROCESS_CASE="$case_mark" bash -c 'while :; do :; done' &
spinner=$!
disown "$spinner"
if IDLE_SETTLE_SECONDS=1 check_idle "a loop, for a negative control" "$spinner" 1 >/dev/null; then fail "negative control: a loop at 100% counted as idle"; else pass "negative control: a loop at 100% doesn't count as idle"; fi
kill_marked "$case_mark"
# Quiet while it settles, and a loop after that: the second it's watched for is what catches it.
new_case
env PROCESS_CASE="$case_mark" bash -c 'sleep 0.5; while :; do :; done' &
spinner=$!
disown "$spinner"
if check_idle "a loop that starts late, for a negative control" "$spinner" 1 >/dev/null; then fail "negative control: a loop that starts after a quiet moment counted as idle"; else pass "negative control: a loop that starts after a quiet moment doesn't count as idle"; fi
kill_marked "$case_mark"
new_case
env PROCESS_CASE="$case_mark" sleep 1000 &
sleeper=$!
disown "$sleeper"
if check_idle "something asleep, for a negative control" "$sleeper" 1 >/dev/null; then pass "negative control: something asleep counts as idle"; else fail "negative control: something asleep didn't count as idle"; fi
kill_marked "$case_mark"

# Each of these has its own SLOPPY_TEST_MARK, as it would if it were run on its own: what this test is running doesn't count against it.
# What they leave is `sleep 1000`, which never stops by itself, so the guard waiting its whole grace for it would only show the same thing again, for 10 s each.
export SLOPPY_GUARD_GRACE_TENTHS=10
for how in leaves leaves-session; do
    new_case
    env -u SLOPPY_TEST_MARK PROCESS_CASE="$case_mark" "$fixtures/guarded.sh" "$how" >"$work/out" 2>&1
    check "guard, a script that $how: fails" test "$?" -eq 1
    check "guard, a script that $how: says what" says "left these running"
    check "guard, a script that $how: says which" says "sleep 1000"
    expect_clean "guard, a script that $how: and it's gone"
done

new_case
env -u SLOPPY_TEST_MARK PROCESS_CASE="$case_mark" "$fixtures/guarded.sh" fails >"$work/out" 2>&1
check "guard, a failed check: its exit code stays" test "$?" -eq 3
expect_clean "guard, a failed check: nothing's left"

new_case
env -u SLOPPY_TEST_MARK PROCESS_CASE="$case_mark" PROC_READY="$work/ready" GUARDED_LIMIT=1 "$fixtures/guarded.sh" hangs >"$work/out" 2>&1
check "guard, past its time limit: fails" test "$?" -eq 124
check "guard, past its time limit: says so" says "time limit of 1 seconds"
expect_clean "guard, past its time limit: nothing's left"

new_case
env -u SLOPPY_TEST_MARK PROCESS_CASE="$case_mark" PROC_READY="$work/ready" GUARDED_LIMIT=1 "$fixtures/guarded.sh" hangs-past-sigterm >"$work/out" 2>&1
check "guard, past its time limit and ignoring SIGTERM: fails" test "$?" -eq 137
expect_clean "guard, past its time limit and ignoring SIGTERM: nothing's left"

# A script's guard is for what it started, and not for what the script that ran it has going alongside it, which is how test.sh runs the broken-code sweeps.
for how in passes:0 fails:3 leaves:1; do
    step=${how%:*}
    new_case
    env -u SLOPPY_TEST_MARK PROCESS_CASE="$case_mark" PROC_READY="$work/ready" "$fixtures/guarded.sh" step "$step" >"$work/out" 2>&1
    check "guard, a step that $step: exits with ${how#*:}" test "$?" -eq "${how#*:}"
    check "guard, a step that $step: what's alongside it is still going" says "alongside: still going"
    check "guard, a step that $step: and gets to finish" says "alongside: ended with 0"
    if [ "$step" = leaves ]; then
        check "guard, a step that leaves: says which" says "sleep 1000"
    else
        check "guard, a step that $step: isn't blamed for what's alongside it" test "$(grep -c "left these running" "$work/out")" -eq 0
    fi
    expect_clean "guard, a step that $step: nothing's left"
done

# One script dying can't hide what it left from the one that ran it.
new_case
env -u SLOPPY_TEST_MARK PROCESS_CASE="$case_mark" PROC_READY="$work/ready" "$fixtures/guarded.sh" step-killed >"$work/out" 2>&1
check "guard, a step killed partway: its script fails" test "$?" -eq 1
check "guard, a step killed partway: says what" says "left these running"
check "guard, a step killed partway: says which" says "sleep 1000"
expect_clean "guard, a step killed partway: and it's gone"

# Started from a script, which has a background job ignore these.
ignored=$(env -u SLOPPY_TEST_MARK "$fixtures/guarded.sh" signals </dev/null | cut -f2)
check "guard: a script isn't left ignoring Ctrl-C: $ignored" test "$((16#$ignored & 6))" -eq 0

for signal in INT TERM HUP KILL; do
    # With no parent left to wait for it, what's left is the time limit, which goes for all of it.
    limit=60
    [ "$signal" = KILL ] && limit=1
    start -- env -u SLOPPY_TEST_MARK GUARDED_LIMIT="$limit" "$fixtures/guarded.sh" hangs
    is_ready
    kill "-$signal" "$started"
    expect_clean "guard, SIG$signal to the script: nothing's left"
done

unset SLOPPY_GUARD_GRACE_TENTHS

# A socket that looks like the desktop's, and a negative control: given it plainly, a program does connect, so not doing so below means something. A socket's path has
# a limit, which /proc/self/cwd is a way around.
desktop=$work/desktop
mkdir -p "$desktop"
cc -o "$work/fake_desktop" "$fixtures/fake_desktop.c" || exit 1
start -- sh -c 'cd "$1" && exec "$2" wayland-9 log' _ "$desktop" "$work/fake_desktop"
fake_desktop_case=$case_mark
for _ in $(seq 1 100); do
    [ -S "$desktop/wayland-9" ] && break
    sleep 0.02
done
connections() { cat "$desktop/log" 2>/dev/null | wc -l; }

{ (cd "$desktop" && exec env WAYLAND_DISPLAY=wayland-9 XDG_RUNTIME_DIR=/proc/self/cwd SDL_VIDEODRIVER=wayland GOOEY_INERT=1 timeout -k 1 3 "$gooey" stream); } >/dev/null 2>&1
before=$(connections)
check "negative control: told where the desktop is, a program connects to it" test "$before" -gt 0

new_case
(cd "$desktop" && exec env -u SLOPPY_TEST_MARK PROCESS_CASE="$case_mark" WAYLAND_DISPLAY=wayland-9 DISPLAY=:9 HYPRLAND_INSTANCE_SIGNATURE=real DBUS_SESSION_BUS_ADDRESS="unix:path=$desktop/bus" PULSE_SERVER="unix:$desktop/pulse" PIPEWIRE_REMOTE="$desktop/pipewire" XDG_RUNTIME_DIR=/proc/self/cwd SDL_VIDEODRIVER=wayland GOOEY_INERT=1 PROC_GOOEY="$gooey" "$fixtures/guarded.sh" desktop) >"$work/out" 2>&1
check "the desktop: a test script's variables for it are gone" says "none of them"
check "the desktop: and so is where they'd default to" says "no session directory"
check "the desktop: ordinary settings aren't hidden" says "video driver: wayland"
check "the desktop: a program in a test script can't reach it" test "$(connections)" -eq "$before"
expect_clean "the desktop: nothing's left"
kill_marked "$fake_desktop_case"

echo "$failures failed in tests/processes"
finish_tests
