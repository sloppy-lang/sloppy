#!/usr/bin/env bash
# A whole service stopped by SIGTERM, seen from outside: a server with kept-alive connections, requests in progress, an event stream and a WebSocket, a pool, a queue
# worker with jobs in hand and a schedule, logs and telemetry, and `defer`s in `main`. stop.py does the talking and says what each one got. Once with workers and
# no delay, once on one thread with `stopDelay`, once with that started on a scope by `start` rather than `listen`, and once with a second signal during the delay. It runs under ASan and UBSan, and any report from them fails it.
#
# Times are what a loaded machine can stretch, so each check has room: what comes from a sleep in the server is never early, so its lower bound is 100 ms under
# it, and anything that should be at once has 1 s. An upper bound is at least 2.5 s past what's wanted.
set -u
guard_seconds=300
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
command -v python3 >/dev/null || skip_all "tests/shutdown: no python3"
work=$PWD/build/shutdown
rm -rf "$work"
mkdir -p "$work"
server=$work/server
build/sloppy build --sanitize -o "$server" tests/shutdown/server.slop || exit 1
test_area="shutdown"

results=
run() { # workers, the delay in ms, and `start` for a server started on a scope
    rm -rf "$work/run"
    mkdir -p "$work/run"
    results=$(timeout -k 5 120 python3 -I tests/shutdown/stop.py "$server" "$work/run" "$1" "$2" ${3:+"$3"} 2>&1)
}
said() { sed -n "s|^$1: ||p" <<<"$results"; }
# What a part got, matched against an extended regex.
got() { # what it's about, the part, the pattern
    local value
    value=$(said "$2")
    if [[ $value =~ $3 ]]; then pass "$1"; else fail "$1: got \`$value\`"; fi
}
# A time in what a part got, as "... at N ms", between two bounds.
at() { # what it's about, the part, the least, the most
    local value ms
    value=$(said "$2")
    ms=$(sed -n 's/.* at \([0-9]*\) ms.*/\1/p' <<<"$value")
    if [ -n "$ms" ] && [ "$ms" -ge "$3" ] && [ "$ms" -le "$4" ]; then pass "$1 ($ms ms)"; else fail "$1: got \`$value\`, wanted $3 to $4 ms"; fi
}
took_ms() { said took | tr -dc 0-9; }

run 2 0
if [ -z "$(said 'exit code')" ]; then
    fail "with workers: it didn't run: $results"
else
    is "with workers: a requested stop is a clean exit" 0 "$(said 'exit code')"
    got "with workers: a request in progress finishes, and says the connection's over" "in-flight 1.5 s request" '^200, Connection: close'
    at "with workers: when it ends" "in-flight 1.5 s request" 1000 3700
    got "with workers: one that outlasts drainTimeout is cut off" "in-flight 60 s request" '^closed with nothing'
    at "with workers: after drainTimeout" "in-flight 60 s request" 2900 5500
    at "with workers: an idle kept-alive connection is ended at once" "idle keep-alive 1" 0 1000
    got "with workers: a kept-alive connection that asks again isn't kept" "idle keep-alive 2, asked again at 100 ms" '^(closed with nothing|reset|send failed|200, Connection: close)'
    got "with workers: no new connections" "new connection at 50 ms: /" '^refused'
    got "with workers: no new connections later either" "new connection at 600 ms: /" '^refused'
    got "with workers: an event stream ends" "event stream" '^EOF'
    at "with workers: at once" "event stream" 0 1000
    got "with workers: a WebSocket hears 1001, going away" "websocket" '^close 1001, then EOF'
    at "with workers: at once" "websocket" 0 1000
    is "with workers: the queue's short job finished in its drain" "done, attempt 0" "$(said 'queue: short job')"
    is "with workers: its long job went back in line, uncharged" "pending, attempt 0" "$(said 'queue: long job')"
    is "with workers: nothing more was claimed" 0 "$(said 'queue: ticks run after the signal')"
    is "with workers: and nothing more was scheduled" 0 "$(said 'queue: ticks scheduled after the signal')"
    got "with workers: the server and the queue end, then the defers in main run, innermost first" "order of what ran" '(worker returned, listen returned|listen returned, worker returned), defer pool closed, defer main$'
    got "with workers: the event stream's handler ended" "order of what ran" 'events handler ended'
    is "with workers: the last log line was written" yes "$(said 'log: the last line on stdout')"
    is "with workers: and reached the collector" yes "$(said 'otel: the last log line reached the collector')"
    is "with workers: nothing on stderr" nothing "$(said stderr)"
    took=$(took_ms)
    if [ "$took" -ge 2900 ] && [ "$took" -le 5500 ]; then pass "with workers: it took drainTimeout ($took ms)"; else fail "with workers: it took $took ms"; fi
fi

run 1 1500
if [ -z "$(said 'exit code')" ]; then
    fail "with stopDelay: it didn't run: $results"
else
    is "with stopDelay: a clean exit" 0 "$(said 'exit code')"
    got "with stopDelay: readiness says stopping at once" "new connection at 50 ms: /readyz" '^503 stopping, Connection: close$'
    got "with stopDelay: liveness doesn't" "new connection at 50 ms: /livez" '^200, Connection: close$'
    got "with stopDelay: a new connection is still answered, and not kept" "new connection at 50 ms: /" '^200, Connection: close$'
    got "with stopDelay: and later in the delay" "new connection halfway through the delay: /" '^200, Connection: close$'
    got "with stopDelay: a kept-alive connection that asks again is answered, and not kept" "idle keep-alive 2, asked again at 100 ms" '^200, Connection: close'
    at "with stopDelay: an idle one is ended once the delay is over" "idle keep-alive 1" 1400 4000
    at "with stopDelay: an event stream ends once it's over" "event stream" 1400 4000
    got "with stopDelay: a WebSocket hears 1001" "websocket" '^close 1001'
    at "with stopDelay: once it's over" "websocket" 1400 4000
    got "with stopDelay: a request in progress finishes" "in-flight 1.5 s request" '^200, Connection: close'
    at "with stopDelay: what outlasts it is cut off after the delay and drainTimeout" "in-flight 60 s request" 4400 7000
    is "with stopDelay: the queue doesn't wait for the delay: its long job went back" "pending, attempt 0" "$(said 'queue: long job')"
    got "with stopDelay: then the defers in main" "order of what ran" 'defer pool closed, defer main$'
    is "with stopDelay: nothing on stderr" nothing "$(said stderr)"
fi

# Started on a scope whose body ends on `program.waitForStop()`: the scope's end leaves the stop to the server, so it goes as it does for `listen`, delay and all.
run 1 1500 start
if [ -z "$(said 'exit code')" ]; then
    fail "started on a scope: it didn't run: $results"
else
    is "started on a scope: a clean exit" 0 "$(said 'exit code')"
    got "started on a scope: readiness says stopping at once" "new connection at 50 ms: /readyz" '^503 stopping, Connection: close$'
    got "started on a scope: a new connection is still answered during the delay" "new connection halfway through the delay: /" '^200, Connection: close$'
    at "started on a scope: an idle connection is ended once the delay is over" "idle keep-alive 1" 1400 4000
    got "started on a scope: a request in progress finishes" "in-flight 1.5 s request" '^200, Connection: close'
    at "started on a scope: what outlasts it is cut off after the delay and drainTimeout" "in-flight 60 s request" 4400 7000
    got "started on a scope: the scope ends once the server has, then the defers in main" "order of what ran" 'worker returned, listen returned, defer pool closed, defer main$'
    is "started on a scope: nothing on stderr" nothing "$(said stderr)"
fi

# A second signal during the delay is someone who doesn't want to wait.
rm -rf "$work/run"
mkdir -p "$work/run"
"$server" "$work/run" 1 10000 >"$work/out" 2>"$work/err" &
pid=$!
for _ in $(seq 1 1500); do
    grep -q '^job started long' "$work/out" && break
    sleep 0.01
done
kill -TERM "$pid"
sleep 0.3
before=$(date +%s%3N)
kill -TERM "$pid"
wait "$pid"
code=$?
took=$(($(date +%s%3N) - before))
is "a second signal ends it, as that signal" 143 "$code"
if [ "$took" -le 1000 ]; then pass "at once ($took ms)"; else fail "it took $took ms"; fi

finish_tests
