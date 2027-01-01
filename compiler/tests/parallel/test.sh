#!/usr/bin/env bash
# What running on other cores needs from outside the program: no races as ThreadSanitizer sees them, memory that stops growing when one thread frees what another made, and the
# ways it can end badly. `tests/run/parallel_map.slop` covers what can be seen from inside, and `tests/err/parallel_map.slop` what's refused.
set -u
guard_seconds=300
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
if [ "$(uname)" != Linux ]; then
    skip_all "tests/parallel: this looks in /proc"
fi
work=build/parallel
mkdir -p "$work"
test_area="parallel"
export SLOPPY_STACK_KB=256

no_races() { # a program built with --tsan, and what to give it
    TSAN_OPTIONS="halt_on_error=0 exitcode=66" "$@" >"$work/tsan.out" 2>"$work/tsan.err"
    local code=$?
    [ $code -ne 66 ] && ! grep -q "ThreadSanitizer:" "$work/tsan.err" && return 0
    # The next check writes over these, and one that only fails in a full run leaves nothing else to go by.
    echo "exit $code from $*" >"$work/failed-$(basename "$1").err"
    cat "$work/tsan.err" >>"$work/failed-$(basename "$1").err"
    head -30 "$work/tsan.err"
    return 1
}

says_what_it_should() { # its source: what it printed under no_races is what its `// expect:` lines say
    sed -n 's,^// expect: ,,p' "$1" | diff - "$work/tsan.out"
}

# Runs a program expected to end by itself, and leaves what it said in $work/out and how it ended in $code.
ends() {
    "$1" >"$work/out" 2>"$work/err"
    code=$?
}

# ThreadSanitizer needs glibc, so a musl build has nothing to run this with.
if build/sloppy build --tsan -o "$work/map_tsan" tests/run/parallel_map.slop 2>"$work/build.err"; then
    check "no races in parallelMap" no_races "$work/map_tsan"
    check "and it did the work" says_what_it_should tests/run/parallel_map.slop
    build/sloppy build --tsan -o "$work/task_tsan" tests/run/parallel_task.slop || exit 1
    check "no races in s.parallel and Cancel" no_races "$work/task_tsan"
    check "and it did the work" says_what_it_should tests/run/parallel_task.slop
    build/sloppy build --tsan -o "$work/shared_tsan" tests/run/parallel_shared.slop || exit 1
    check "no races in a shared Atom, Channel and Pool" no_races "$work/shared_tsan"
    check "and it did the work" says_what_it_should tests/run/parallel_shared.slop
    build/sloppy build --tsan -o "$work/map2_tsan" tests/run/parallel_shared_map.slop || exit 1
    check "no races in a SharedMap" no_races "$work/map2_tsan"
    check "and it did the work" says_what_it_should tests/run/parallel_shared_map.slop
    build/sloppy build --tsan -o "$work/late_tsan" tests/run/parallel_channel_late.slop || exit 1
    check "no races on a channel that goes to other cores with tasks already waiting on it" no_races "$work/late_tsan"
    check "and nothing was lost or given twice" says_what_it_should tests/run/parallel_channel_late.slop
    build/sloppy build --tsan -o "$work/adapted_tsan" tests/run/fn_value_conversions_parallel.slop || exit 1
    check "no races in function values converted to another fn, on other cores and through a channel" no_races "$work/adapted_tsan"
    check "and they were called" says_what_it_should tests/run/fn_value_conversions_parallel.slop
    build/sloppy build --tsan -o "$work/libraries_tsan" tests/parallel/libraries.slop || exit 1
    check "no races logging and using files and tasks from other cores" no_races "$work/libraries_tsan"
    build/sloppy build --tsan -o "$work/data_tsan" tests/parallel/data_libraries.slop || exit 1
    check "no races in json, regex, time and crypto" no_races "$work/data_tsan"
    build/sloppy build --tsan -o "$work/bind_tsan" tests/parallel/bind_while_serving.slop || exit 1
    check "no races binding a server while another serves, or stopping one from elsewhere" no_races "$work/bind_tsan"
    check "and it answered" grep -q "^2400$" "$work/tsan.out"
    check "and the stop from another core got there" grep -q "^\[true\]$" "$work/tsan.out"
    build/sloppy build --tsan -o "$work/otel_tsan" tests/parallel/otel_counters.slop || exit 1
    check "no races in a program's telemetry, even from inside an update" no_races "$work/otel_tsan"
    check "and every update happened" grep -q "^4000 4000$" "$work/tsan.out"
    build/sloppy build --tsan -o "$work/sinks_tsan" tests/parallel/sinks.slop || exit 1
    check "a sink that holds what can change stays on its thread" no_races "$work/sinks_tsan"
    check "and what other cores logged went to the console" grep -q "^done 2000 2000 kept 0 0$" "$work/tsan.out"
    build/sloppy build --tsan -o "$work/stress" tests/parallel/stress.slop || exit 1
    check "work that's cancelled, panics and ends while it's sent between cores: no races" no_races "$work/stress" 3000
    check "and all of it has ended by the time its scope is over" grep -qx ok "$work/tsan.out"
    if command -v openssl >/dev/null; then
        openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout "$work/key.pem" -out "$work/cert.pem" -days 2 -subj /CN=localhost -addext subjectAltName=DNS:localhost,IP:127.0.0.1 2>/dev/null
        build/sloppy build --tsan -o "$work/tls_tsan" tests/parallel/tls_both_ends.slop || exit 1
        check "no races with TLS at both ends on every core" no_races "$work/tls_tsan" "$work/cert.pem" "$work/key.pem"
        check "and it all came back" grep -q "^480$" "$work/tsan.out"
        build/sloppy build --tsan -o "$work/first_tsan" tests/parallel/first_uses.slop || exit 1
        check "no races between first uses of TLS, HTTP/2, the log and a child" no_races "$work/first_tsan" "$work/cert.pem"
        check "and each did what it should" grep -q "^worked 120$" "$work/tsan.out"
    fi
else
    echo "SKIPPED ThreadSanitizer isn't available here: $(head -1 "$work/build.err")"
fi

build/sloppy build --release -o "$work/memory" tests/parallel/memory.slop || exit 1
ends "$work/memory"
early=$(sed -n 's/^early //p' "$work/out")
late=$(sed -n 's/^late //p' "$work/out")
check "memory: it ran" test "$code" -eq 0
# With nothing handing blocks back, every round would carve more, and this would be hundreds of times as much.
check "memory: stops growing when another thread frees what's made" test "$late" -lt "$((early * 2))"

build/sloppy build -o "$work/overflow" tests/parallel/overflow.slop || exit 1
ends "$work/overflow"
check "a stack overflow on another core: says so" grep -q "stack overflow in a task" "$work/err"
check "a stack overflow on another core: exit code" test "$code" -eq 101

build/sloppy build -o "$work/serve" tests/parallel/serve.slop || exit 1
ends "$work/serve"
check "a server can't start on another core" grep -q "can't be started from a task on another core" "$work/err"

build/sloppy build -o "$work/crossing" tests/parallel/stream_crossing.slop || exit 1
ends "$work/crossing"
check "a connection hidden in a closure can't go to another core" grep -q "http.Stream<string>. is only safe on the thread that made it" "$work/err"
check "and the request is told" grep -q "^500$" "$work/out"

build/sloppy build --release -o "$work/zone" tests/parallel/borrowed_zone.slop || exit 1
env -u TZ "$work/zone" >"$work/out" 2>"$work/err"
check "looking up a named zone changes nothing another thread can see" grep -q "^seen 0$" "$work/out"

build/sloppy build --release -o "$work/lines" tests/parallel/whole_lines.slop || exit 1
ends "$work/lines"
check "a line from one core can't land inside another's" test "$(awk 'length($0) != 300' "$work/out" | wc -l)" -eq 0
check "and they're all there" test "$(wc -l <"$work/out")" -eq 30000

build/sloppy build -o "$work/stop" tests/parallel/stop_from_another_core.slop || exit 1
ends "$work/stop"
check "another core can wait to be told to stop" test "$(tr '\n' ' ' <"$work/out")" = "false true "

build/sloppy build -o "$work/queued" tests/parallel/cancel_queued.slop || exit 1
if command -v taskset >/dev/null; then
    one_cpu=$(taskset -pc $$ | sed 's/.*: //; s/[-,].*//')
    timeout -k 2 10 taskset -c "$one_cpu" "$work/queued" >"$work/out" 2>"$work/err"
    check "a cancel that comes while an s.parallel waits for its turn on its worker stops it" grep -q "^ended$" "$work/out"
else
    echo "SKIPPED a cancel while an s.parallel waits for its turn: no taskset to keep it to one CPU"
fi

build/sloppy build -o "$work/quota" tests/parallel/cores.slop || exit 1
check "limit: more than the items is fine" env "$work/quota"

# Other cores are only started in a program's first moments, so it's started many times.
build/sloppy build -o "$work/starting" tests/parallel/starting.slop || exit 1
for _ in $(seq 1 30); do timeout -k 2 10 "$work/starting"; done >"$work/out" 2>"$work/err"
is "work on other cores can start more there while those are still being started" "30 24" "$(sort "$work/out" | uniq -c | xargs)"

# A test with a timeout is forked from the process that ran the tests before it, which can have used other cores: it starts its own.
timeout -k 5 60 build/sloppy test tests/parallel/after_timed_test.slop >"$work/out" 2>&1
check "a test with a timeout can use other cores after a test before it did" grep -q "^2 passed, 0 failed$" "$work/out"

finish_tests
