#!/usr/bin/env bash
# A server with several workers, seen from outside: signals, exit codes, and what a crash does. It runs under ASan and
# UBSan, and any report from them fails it. `tests/run/http_workers.slop` covers what can be seen from inside the process.
set -u
guard_seconds=300
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
if [ "$(uname)" != Linux ]; then
    skip_all "tests/workers: this looks in /proc"
fi
work=build/workers
mkdir -p "$work"
server=$work/server
build/sloppy build --sanitize -o "$server" tests/workers/server.slop || exit 1

test_area="workers"

server_pid=
port=
# Its own process group, so that a Ctrl-C can be sent the way a terminal sends one, to every process in it.
start() { # workers, drain, and the port if it matters
    : >"$work/out"
    : >"$work/err"
    setsid "$server" "${3:-0}" "$1" "$2" >"$work/out" 2>"$work/err" &
    server_pid=$!
    port=
    for _ in $(seq 1 500); do
        port=$(sed -n 's/^port //p' "$work/out")
        [ -n "$port" ] && break
        sleep 0.01
    done
    # The workers each have to have their own socket before there's anything to ask them.
    sleep 0.2
}

is_gone() { ! kill -0 "$1" 2>/dev/null; }
within() { # seconds, then a command to keep trying
    local until_ms=$(($(date +%s%3N) + $1 * 1000))
    shift
    until "$@"; do
        [ "$(date +%s%3N)" -lt "$until_ms" ] || return 1
        sleep 0.01
    done
}

clean_up() {
    [ -n "$server_pid" ] && kill -KILL "$server_pid" 2>/dev/null
    wait "$server_pid" 2>/dev/null
}
trap clean_up EXIT

request() { # the path, and prints the whole response. It's over when the server closes it.
    exec 3<>"/dev/tcp/127.0.0.1/$port" || return 1
    printf 'GET %s HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n' "$1" >&3
    timeout 5 cat <&3
    exec 3<&- 3>&-
}
body() { request "$1" | tail -n 1; }
no_reports() { ! grep -q -E 'AddressSanitizer|LeakSanitizer|runtime error' "$work/err"; }
exit_code_is() { # waits for the server
    wait "$server_pid"
    local got=$?
    server_pid=
    [ "$got" -eq "$1" ]
}
all_answer() { # that many different workers get answers
    local seen=" " who _
    for _ in $(seq 1 80); do
        who=$(body /pid)
        case $who in '') return 1 ;; esac
        case $seen in *" $who "*) ;; *) seen="$seen$who " ;; esac
    done
    [ "$(echo $seen | wc -w)" -eq "$1" ]
}

every_answer_is() { # the path, and what each of many answers to it has to be, whichever worker gives it
    local _
    for _ in $(seq 1 60); do [ "$(body "$1")" = "$2" ] || return 1; done
}

start 3 5000
check "they all answer" all_answer 3
check "a top-level let made before main reads the same on every worker" every_answer_is /greeting "hello from workers, 3 tags"
request /slow >"$work/slow" &
reader=$!
sleep 0.1
kill -TERM "$server_pid"
wait "$reader"
check "SIGTERM: what's in progress finishes" grep -q "slow but done" "$work/slow"
check "SIGTERM: exits with 0" exit_code_is 0
check "SIGTERM: main goes on after serving" test "$(grep -c "^stopped$" "$work/out")" -eq 1
check "SIGTERM: no reports" no_reports

start 3 5000
request /slow >"$work/slow" &
reader=$!
sleep 0.1
kill -INT -- "-$server_pid"
wait "$reader"
check "Ctrl-C to the group: what's in progress finishes" grep -q "slow but done" "$work/slow"
check "Ctrl-C to the group: exits with 0" exit_code_is 0
check "Ctrl-C to the group: nothing about it on stderr" test ! -s "$work/err"

start 2 60000
body /spin >/dev/null &
reader=$!
sleep 0.2
kill -TERM "$server_pid"
sleep 0.2
kill -TERM "$server_pid"
check "asked twice: it goes" within 2 is_gone "$server_pid"
check "asked twice: exits as a signal would" exit_code_is 143
kill "$reader" 2>/dev/null
wait "$reader" 2>/dev/null

# Stuck computing, so it can't be cancelled, and that can't keep the program from ending.
start 2 100
for fd in 4 5 6 7; do
    eval "exec $fd<>/dev/tcp/127.0.0.1/$port"
    printf 'GET /spin HTTP/1.1\r\nHost: x\r\n\r\n' >&"$fd"
done
sleep 0.2
pid=$server_pid
kill -TERM "$server_pid"
check "stuck past its time: it goes" within 5 is_gone "$pid"
check "stuck past its time: still a clean exit" exit_code_is 0
check "stuck past its time: says so" grep -q "didn't stop in time" "$work/err"
exec 4<&- 4>&- 5<&- 5>&- 6<&- 6>&- 7<&- 7>&-

# They're one process, so a crash in one is all of them.
start 3 5000
pid=$server_pid
body /die >/dev/null
check "a crash: the whole program goes" within 3 is_gone "$pid"
check "a crash: as the signal says" exit_code_is 137

start 2 5000
first_port=$port
"$server" "$first_port" 2 5000 >"$work/second.out" 2>"$work/second.err"
code=$?
check "a second copy: refused" test "$code" -ne 0
check "a second copy: says why" grep -qE "Address (already )?in use" "$work/second.err"
check "a second copy: the first is still fine" all_answer 2
body /print >/dev/null
kill -TERM "$server_pid"
check "the same port straight after" exit_code_is 0
check "only printed once before starting" test "$(grep -c '^port ' "$work/out")" -eq 1
check "a worker's output isn't lost" grep -q "printed by a worker" "$work/out"
start 2 5000 "$first_port"
check "the same port straight after, in TIME_WAIT" test "$port" = "$first_port"
check "the same port straight after: answers" all_answer 2
kill -TERM "$server_pid"
check "the same port straight after: stops" exit_code_is 0

check "no reports at the end" no_reports
finish_tests
