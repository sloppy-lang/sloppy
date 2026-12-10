#!/usr/bin/env bash
# `import std/log` seen from outside, with real files, pipes, signals and processes, built under ASan and UBSan with leak checks and then with --release, whose free lists ASan
# bypasses. `tests/run/log_sink.slop` and `tests/run/template.slop` cover what can be seen from inside a program.
set -u
guard_seconds=600
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
work=$PWD/build/log
rm -rf "$work"
mkdir -p "$work"
export SLOPPY_CHECK_LEAKS=1

test_area="log"
has() { grep -q -- "$2" "$1"; }
has_not() { ! grep -q -- "$2" "$1"; }
lines_in() { # a file, a number
    [ "$(wc -l <"$1")" -eq "$2" ]
}
no_reports() { has_not "$1" 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked '; }
within() { # seconds, then a command to keep trying
    local until_ms=$(($(date +%s%3N) + $1 * 1000))
    shift
    until "$@"; do
        [ "$(date +%s%3N)" -lt "$until_ms" ] || return 1
        sleep 0.01
    done
}
# Passes a program's stderr on, and writes when it said it gave up on what it couldn't write, in µs, to $work/stall_gave_up.
when_it_gives_up() {
    local line
    while IFS= read -r line || [ -n "$line" ]; do
        case $line in "log: gave up on"*) echo "${EPOCHREALTIME/./}" >"$work/stall_gave_up" ;; esac
        printf '%s\n' "$line"
    done
}

# Each way a program can end, with the line that's logged last still in the ring, because the writers have been told to hold on to what they get for a minute. So nothing but the
# end of the program can be what writes it. The stdout it's given is a file, which is what puts stdout's line in a ring too.
ending() { # how, and what's expected of the exit code
    local how=$1 want=$2 dir=$work/ending_${flavour}_$1
    rm -rf "$dir"
    mkdir -p "$dir"
    SLOPPY_LOG_HOLD_MS=60000 "$program" ending "$how" "$dir/app.log" >"$dir/out" 2>"$dir/err" </dev/null
    local got=$?
    check "$flavour, $how: exits with $want, not $got" test "$got" -eq "$want"
    check "$flavour, $how: the file has the last line" has "$dir/app.log" 'orders: last line'
    check "$flavour, $how: stdout has the last line" has "$dir/out" 'orders: last line'
    check "$flavour, $how: no reports" no_reports "$dir/err"
}

signalled() { # a signal
    local signal=$1 dir=$work/signalled_${flavour}_$1
    rm -rf "$dir"
    mkdir -p "$dir"
    # It waits on stdin, which has to stay open.
    mkfifo "$dir/in"
    # A background job starts with SIGINT ignored, which a program leaves alone, so this has to undo that.
    SLOPPY_LOG_HOLD_MS=60000 env --default-signal=INT "$program" ending signal "$dir/app.log" >"$dir/out" 2>"$dir/err" <"$dir/in" &
    local pid=$!
    exec 7>"$dir/in"
    check "$flavour, $signal: it gets going" within 20 has "$dir/out" '^ready'
    # The line's in the ring, and held there.
    check "$flavour, $signal: nothing written yet" test ! -s "$dir/app.log"
    kill "-$signal" "$pid"
    wait "$pid"
    local got=$?
    exec 7>&-
    case $signal in
    TERM) check "$flavour, $signal: still dies of it, as 143 is, not $got" test "$got" -eq 143 ;;
    INT) check "$flavour, $signal: still dies of it, as 130 is, not $got" test "$got" -eq 130 ;;
    esac
    check "$flavour, $signal: the file has the last line" has "$dir/app.log" 'orders: last line'
    check "$flavour, $signal: stdout has the last line" has "$dir/out" 'orders: last line'
    check "$flavour, $signal: no reports" no_reports "$dir/err"
}

# A mutation run only needs the one that takes less time.
for flavour in ${1:-sanitized release}; do
    program=$work/logs_$flavour
    server=$work/server_$flavour
    plain=$work/plain_$flavour
    how=--release
    [ "$flavour" = sanitized ] && how=--sanitize
    build/sloppy build "$how" -o "$program" tests/log/logs.slop || exit 1
    build/sloppy build "$how" -o "$server" tests/log/server.slop || exit 1
    build/sloppy build "$how" -o "$plain" tests/log/plain.slop || exit 1

    # With no setup: stdout, `info`, and hierarchical rules from outside. Nothing here starts a thread, which is only seen in that it doesn't need one.
    "$program" levels >"$work/out" 2>"$work/err"
    check "$flavour: no setup means info" test "$(grep -c ' other: ' "$work/out")" -eq 3
    check "$flavour: no setup shows no debug" has_not "$work/out" 'DEBUG'
    check "$flavour: a line looks like one" grep -qE '^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9:]{8}\.[0-9]{3} INFO  orders: info$' "$work/out"
    check "$flavour: no reports" no_reports "$work/err"

    SLOPPY_LOG='warn,orders=debug,orders.billing=trace,other=off' "$program" levels >"$work/out" 2>"$work/err"
    check "$flavour: orders by name" test "$(grep -c ' orders: ' "$work/out")" -eq 4
    check "$flavour: the name below it, more" test "$(grep -c ' orders.billing: ' "$work/out")" -eq 5
    check "$flavour: off" has_not "$work/out" ' other: '
    SLOPPY_LOG='orders.billing=trace,orders=error' "$program" levels >"$work/out" 2>"$work/err"
    check "$flavour: the nearest rule, whatever order they're in" test "$(grep -c ' orders.billing: ' "$work/out")" -eq 5
    check "$flavour: and the one above it stays as it was" test "$(grep -c ' orders: ' "$work/out")" -eq 1
    SLOPPY_LOG='error' "$program" levels >"$work/out" 2>"$work/err"
    check "$flavour: a bare level is everything" test "$(wc -l <"$work/out")" -eq 3
    SLOPPY_LOG='oops=loud,info' "$program" levels >"$work/out" 2>"$work/err"
    check "$flavour: a wrong rule is said" has "$work/err" 'oops=loud'
    check "$flavour: and doesn't stop the rest" test "$(grep -c ' other: ' "$work/out")" -eq 3

    "$program" formats >"$work/out" 2>"$work/err"
    check "$flavour: text has the cause and the context" grep -q 'ERROR orders: can.t ship 7 to oslo requestId=a1 cause: no stock$' "$work/out"
    check "$flavour: text is one line a record, whatever's in it" lines_in "$work/out" 2
    check "$flavour: text shows *** for a secret" has "$work/out" 'line\\nbreak \*\*\* Order { id: 7, site: "oslo" }'
    check "$flavour: text never has the secret" has_not "$work/out" 'hunter2'
    SLOPPY_LOG_FORMAT=json "$program" formats >"$work/out" 2>"$work/err"
    check "$flavour: json, with fields" grep -qE '^\{"time":"[0-9T:.-]+Z","level":"error","logger":"orders","message":"can.t ship 7 to oslo","fields":\{"order.id":7,"order.site":"oslo"\},"context":\{"requestId":"a1"\},"cause":"no stock"\}$' "$work/out"
    check "$flavour: json has what's Marshal as itself" has "$work/out" '"order":{"id":7,"site":"oslo"}'
    check "$flavour: json has *** for a secret" has "$work/out" '"secret":"\*\*\*"'
    check "$flavour: json never has the secret" has_not "$work/out" 'hunter2'
    check "$flavour: json is one line a record" lines_in "$work/out" 2
    "$program" secrets >"$work/out" 2>"$work/err"
    check "$flavour: text shows a record's secret as ***" has "$work/out" 'password: \*\*\*'
    check "$flavour: text never has it, in a record, a list, a generic or a context" has_not "$work/out" 'hunter2'
    SLOPPY_LOG_FORMAT=json "$program" secrets >"$work/out" 2>"$work/err"
    check "$flavour: json writes a record's secret as ***" has "$work/out" '"login":{"user":"ada","password":"\*\*\*"}'
    check "$flavour: json writes a list of them as ***" has "$work/out" '"many":\["\*\*\*","\*\*\*"\]'
    check "$flavour: json writes a generic's as ***" has "$work/out" '"held":{"value":{"user":"ada","password":"\*\*\*"}}'
    check "$flavour: json writes a context's as ***" has "$work/out" '"who":{"user":"ada","password":"\*\*\*"}'
    check "$flavour: json never has it, in a record, a list, a generic or a context" has_not "$work/out" 'hunter2'
    SLOPPY_LOG_FORMAT=json "$program" bytes >"$work/out" 2>"$work/err"
    check "$flavour: json writes a record's Bytes as their size" has "$work/out" '"upload":{"name":"a.png","data":"<6 bytes>","parts":\["<2 bytes>"\]}'
    check "$flavour: json writes Bytes alone as their size" has "$work/out" '"alone":"<6 bytes>"'
    check "$flavour: json writes a context's Bytes as their size" has "$work/out" '"held":{"value":{"name":"a.png","data":"<6 bytes>","parts":\["<2 bytes>"\]}}'
    check "$flavour: json.encode still writes them as base64" has "$work/out" '^{"name":"a.png","data":"c2VjcmV0","parts":\["AQI="\]}$'
    check "$flavour: a log never has them in base64" test "$(grep -c 'c2VjcmV0' "$work/out")" -eq 1
    SLOPPY_LOG_FORMAT=yaml "$program" formats >"$work/out" 2>"$work/err"
    check "$flavour: a wrong format is said" has "$work/err" 'SLOPPY_LOG_FORMAT is `yaml`'
    check "$flavour: and it's text" has "$work/out" 'ERROR orders'

    "$program" order >"$work/out" 2>"$work/err"
    # A simple program has no thread to show for it, when stdout can be written to as it is.
    if [ -d /proc/self/task ] && [ "$flavour" = release ]; then
        mkfifo "$work/in" "$work/simple_out"
        cat "$work/simple_out" >"$work/out" &
        reader=$!
        "$program" simple <"$work/in" >"$work/simple_out" 2>"$work/err" &
        pid=$!
        exec 7>"$work/in"
        check "$flavour, simple: it gets going" within 20 has "$work/out" '^ready'
        check "$flavour, simple: no threads" test "$(ls "/proc/$pid/task" | wc -l)" -eq 1
        exec 7>&-
        wait "$pid"
        wait "$reader"
        check "$flavour, simple: wrote the line" has "$work/out" 'nothing else going on'
        rm -f "$work/in" "$work/simple_out"
    fi

    # Through a pipe, since a file goes through the ring.
    "$program" order 2>"$work/err" | cat >"$work/out"
    check "$flavour: stays in order with print" test "$(sed -E 's/^[0-9-]+ [0-9:.]+ INFO  orders: //' "$work/out" | tr '\n' '|')" = "printed first|logged second|printed third|"

    ending return 0
    ending exit 3
    ending panic 101
    for how in "return 0" "exit 3" "panic 101"; do
        set -- $how
        dir=$work/plain_${flavour}_$1
        rm -rf "$dir"
        mkdir -p "$dir"
        SLOPPY_LOG_HOLD_MS=60000 "$plain" "$1" "$dir/app.log" >"$dir/out" 2>"$dir/err" </dev/null
        got=$?
        check "$flavour, no tasks, $1: exits with $2, not $got" test "$got" -eq "$2"
        check "$flavour, no tasks, $1: the file has the last line" has "$dir/app.log" 'orders: last line'
        check "$flavour, no tasks, $1: stdout has the last line" has "$dir/out" 'orders: last line'
        check "$flavour, no tasks, $1: no reports" no_reports "$dir/err"
    done
    signalled TERM
    signalled INT

    # Told to stop, with `program.*`: that takes the signal from what `log` put there, and the program goes on to finish properly.
    dir=$work/stopped
    rm -rf "$dir"
    mkdir -p "$dir"
    SLOPPY_LOG_HOLD_MS=60000 "$program" ending stop "$dir/app.log" >"$dir/out" 2>"$dir/err" </dev/null &
    pid=$!
    check "$flavour, stop: it gets going" within 20 has "$dir/out" '^ready'
    kill -TERM "$pid"
    wait "$pid"
    got=$?
    check "$flavour, stop: finishes properly, not $got" test "$got" -eq 0
    check "$flavour, stop: the file has what came after" has "$dir/app.log" 'orders: after being told'
    check "$flavour, stop: stdout has what came after" has "$dir/out" 'orders: after being told'

    # A sink that fails can't stop stdout, or the program, and it's only said once.
    "$program" failing /dev/full >"$work/out" 2>"$work/err"
    got=$?
    check "$flavour, disk full: exits as usual, not $got" test "$got" -eq 0
    check "$flavour, disk full: stdout has it all" lines_in "$work/out" 5
    check "$flavour, disk full: said once" test "$(grep -c 'log: can.t write to /dev/full' "$work/err")" -eq 1
    "$program" failing "$work/nowhere/at/all.log" >"$work/out" 2>"$work/err"
    got=$?
    check "$flavour, no such directory: exits as usual, not $got" test "$got" -eq 0
    check "$flavour, no such directory: stdout has it all" lines_in "$work/out" 5
    check "$flavour, no such directory: said once" test "$(grep -c 'log: can.t open .*nowhere' "$work/err")" -eq 1

    # Nobody reading stdout: lines are lost rather than anything waiting, tasks keep running, it says so, and it doesn't wait for long at the end. Nothing reads until the
    # program has ended, or a minute is up, so one that waited on its stdout at the end could only end after that minute. What's timed is from the end of main to when
    # the log library says it gave up on stdout, which is what its limit of 2 s at the end is about, or to the end of the process if it never says so. The logging
    # before it, and the leak check and the rest of a sanitized program's exit after it, which take seconds on a slow and busy machine, are left out.
    rm -f "$work/stall_ended" "$work/stall_unread" "$work/stall_gave_up"
    (
        "$program" stall 200000 2>&1 >&3 3>&- | when_it_gives_up >"$work/stall_err"
        echo "${PIPESTATUS[0]}" >"$work/stall_code"
        echo "${EPOCHREALTIME/./}" >"$work/stall_ended"
    ) 3>&1 | {
        within 60 test -s "$work/stall_ended" && echo yes >"$work/stall_unread"
        cat >/dev/null
    }
    main_ended=$(sed -n 's/^main ended at \([0-9]*\)$/\1/p' "$work/stall_err")
    took=$(($(cat "$work/stall_gave_up" 2>/dev/null || cat "$work/stall_ended") / 1000 - ${main_ended:-0}))
    echo "  a full pipe: over in $took ms after main"
    check "$flavour, a full pipe: exits as usual" test "$(cat "$work/stall_code")" -eq 0
    check "$flavour, a full pipe: ends with nobody reading" test -s "$work/stall_unread"
    check "$flavour, a full pipe: only waits so long at the end" test "$took" -lt 4500
    check "$flavour, a full pipe: says what it gave up on" has "$work/stall_err" 'log: gave up on the last [0-9]* bytes, because stdout'
    said=$(sed -n 's/^logged in \([0-9]*\) ms, \([0-9]*\) of them on a CPU, and waited \([0-9]*\) ms for a CPU$/\1 \2 \3/p' "$work/stall_err")
    read -r logged_ms ran_ms queued_ms <<<"$said"
    worst_ms=$(sed -n 's/^ticks [0-9]* worst \([0-9]*\) ms$/\1/p' "$work/stall_err")
    echo "  a full pipe: logging took ${logged_ms:-?} ms, ${ran_ms:-?} of them on a CPU, besides ${queued_ms:-?} ms waiting for a CPU, and tasks waited ${worst_ms:-?} ms at worst"
    # Waiting is the time it was neither on a CPU nor waiting for one, as when a write blocks.
    check "$flavour, a full pipe: logging doesn't wait for it" test "$((${logged_ms:-99999} - ${ran_ms:-0}))" -lt 3500
    check "$flavour, a full pipe: says it lost some" has "$work/stall_err" 'log: lost [0-9]* lines, because stdout'
    check "$flavour, a full pipe: no reports" no_reports "$work/stall_err"

    # Keeping N, by size.
    dir=$work/keeping_$flavour
    mkdir -p "$dir"
    "$program" lines a 5000 "$dir/app.log" 2000 2 >"$work/out" 2>"$work/err"
    check "$flavour, keeping 2: the file and two old ones" test "$(ls "$dir" | tr '\n' ' ')" = "app.log app.log.1 app.log.2 "
    check "$flavour, keeping 2: the newest line is in the file" has "$dir/app.log" 'orders: a 4999$'
    check "$flavour, keeping 2: the old ones are in order" test "$(tail -n 1 "$dir/app.log.2" | sed 's/.* //')" -lt "$(tail -n 1 "$dir/app.log.1" | sed 's/.* //')"
    check "$flavour, keeping 2: none past its size by more than a batch" test "$(stat -c %s "$dir/app.log.1")" -le 12000
    check "$flavour, keeping 2: no reports" no_reports "$work/err"
    rm -f "$dir"/*
    "$program" lines a 1000 "$dir/app.log" 2000 0 >"$work/out" 2>"$work/err"
    check "$flavour, keeping none: only the file" test "$(ls "$dir" | tr '\n' ' ')" = "app.log "
    rm -f "$dir"/*
    "$program" lines a 1000 "$dir/app.log" never 7 >"$work/out" 2>"$work/err"
    check "$flavour, never: only the file" test "$(ls "$dir" | tr '\n' ' ')" = "app.log "
    check "$flavour, never: all of it" lines_in "$dir/app.log" 1000

    # Daily: a file from yesterday goes, at the first line today, and today's stays.
    rm -f "$dir"/*
    echo "from yesterday" >"$dir/app.log"
    touch -d '2 days ago' "$dir/app.log"
    "$program" lines a 1 "$dir/app.log" daily 7 >"$work/out" 2>"$work/err"
    check "$flavour, daily: yesterday's moved over" test "$(cat "$dir/app.log.1")" = "from yesterday"
    check "$flavour, daily: the new line's on its own" lines_in "$dir/app.log" 1
    "$program" lines b 1 "$dir/app.log" daily 7 >"$work/out" 2>"$work/err"
    check "$flavour, daily: the same day stays" lines_in "$dir/app.log" 2
    check "$flavour, daily: nothing else moved" test "$(ls "$dir" | tr '\n' ' ')" = "app.log app.log.1 "

    # Separate processes sharing a file, rotating it all the while: every line is whole, and each of them is there.
    dir=$work/shared_$flavour
    mkdir -p "$dir"
    pids=
    for who in p q r s; do
        "$program" lines "$who" 4000 "$dir/app.log" 8000 1000 >"$work/out_$who" 2>"$work/err_$who" &
        pids="$pids $!"
    done
    for pid in $pids; do wait "$pid" || fail "$flavour, shared: a process failed"; done
    cat "$dir"/app.log* >"$work/shared_all"
    check "$flavour, shared: it rotated" test "$(ls "$dir" | wc -l)" -gt 10
    check "$flavour, shared: every line" lines_in "$work/shared_all" 16000
    check "$flavour, shared: every line whole" test "$(grep -cE '^[0-9-]+ [0-9:.]+ INFO  orders: [pqrs] [0-9]+$' "$work/shared_all")" -eq 16000
    check "$flavour, shared: none twice" test "$(sed 's/.*orders: //' "$work/shared_all" | sort -u | wc -l)" -eq 16000
    for who in p q r s; do check "$flavour, shared: no reports from $who" no_reports "$work/err_$who"; done

    # And what's meant by that, a server with workers. They inherit the file, and each writes and rotates it for itself. What's in a worker's ring at the end gets written, too.
    dir=$work/workers_$flavour
    mkdir -p "$dir"
    SLOPPY_LOG_HOLD_MS=20 "$server" "$dir/app.log" 4000 3 >"$dir/out" 2>"$dir/err" &
    supervisor=$!
    check "$flavour, workers: it gets going" within 20 has "$dir/out" '^port '
    port=$(sed -n 's/^port //p' "$dir/out")
    sent=0
    for i in $(seq 1 60); do
        exec 3<>"/dev/tcp/127.0.0.1/$port" || break
        printf 'GET /log?id=%d HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n' "$i" >&3
        timeout 10 cat <&3 >/dev/null
        exec 3<&- 3>&-
        sent=$((sent + 1))
    done
    kill -TERM "$supervisor"
    wait "$supervisor"
    got=$?
    check "$flavour, workers: stops as usual, not $got" test "$got" -eq 0
    cat "$dir"/app.log* >"$work/workers_all"
    check "$flavour, workers: all the requests went" test "$sent" -eq 60
    # 20 a request, and `started` once, from before there were workers. If buffered lines were inherited by a fork, it would be there more than once.
    check "$flavour, workers: every line" lines_in "$work/workers_all" 1201
    check "$flavour, workers: every line whole" test "$(grep -cE '^[0-9-]+ [0-9:.]+ INFO  requests: (request [0-9]+ line [0-9]+|started)$' "$work/workers_all")" -eq 1201
    check "$flavour, workers: it rotated" test "$(ls "$dir"/app.log* | wc -l)" -gt 2
    check "$flavour, workers: no reports" no_reports "$dir/err"
done

if [ "$failures" -gt 0 ]; then
    echo "$failures failed"
    exit 1
fi
echo "ok tests/log"
