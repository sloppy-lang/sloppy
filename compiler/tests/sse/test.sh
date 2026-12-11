#!/usr/bin/env bash
# Server-sent events seen from outside, with curl and a raw socket: what goes over the wire, clients that leave or don't read, and how a stream ends when the server's told to stop, alone, with
# workers, with TLS and under `--watch`. Then `fetch`'s end: tests/sse/reader.slop reads `/wire` as a real EventSource does, and tests/sse/client.slop has the rest.
# It runs under ASan and UBSan with leak checking, and any report from them fails it.
set -u
guard_seconds=300
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
if [ "$(uname)" != Linux ]; then
    skip_all "tests/sse: this looks in /proc"
fi
work=$PWD/build/sse
rm -rf "$work"
mkdir -p "$work"
server=$work/server
build/sloppy build --sanitize -o "$server" tests/sse/server.slop || exit 1
build/sloppy build --sanitize -o "$work/reader" tests/sse/reader.slop || exit 1
export SLOPPY_CHECK_LEAKS=1
. tests/idle.sh

test_area="sse"
within() { # seconds, then a command to keep trying
    local until_ms=$(($(date +%s%3N) + $1 * 1000))
    shift
    until "$@"; do
        [ "$(date +%s%3N)" -lt "$until_ms" ] || return 1
        sleep 0.01
    done
}

pid=
port=
scheme=http
started=()
start() { # what goes to the server
    : >"$work/out"
    : >"$work/err"
    "$server" "$@" >"$work/out" 2>"$work/err" &
    pid=$!
    port=
    for _ in $(seq 1 1000); do
        port=$(sed -n 's/^port //p' "$work/out")
        [ -n "$port" ] && return
        sleep 0.01
    done
    fail "the server didn't start"
    cat "$work/err"
    exit 1
}
clean_up() {
    local one
    for one in ${started[@]+"${started[@]}"} $pid; do kill -KILL "$one" 2>/dev/null; done
    wait 2>/dev/null
}
trap clean_up EXIT

CURL=(curl -sS --max-time 20 --cacert "$work/good-cert.pem")
url() { echo "$scheme://localhost:$port$1"; }
ask() { "${CURL[@]}" "$@"; }
count() { ask "$(url /count)" | tr -d '"'; }
listen() { # a file for what it hears, then what to ask for. Sets `client`
    local into=$1
    shift
    curl -sS -N --max-time 60 --cacert "$work/good-cert.pem" -o "$into" "$@" 2>/dev/null &
    client=$!
    started+=("$client")
}
says() { # a file, and what should be in it
    grep -qF -- "$2" "$1" 2>/dev/null
}
count_is() { [ "$(count)" = "$1" ]; }
sanitizers_quiet() { ! grep -qE 'AddressSanitizer|LeakSanitizer|runtime error' "$work/err"; }
# Stopped, it should go about at once rather than at the end of its drain, which is 5 seconds, with nothing to report. Takes whatever `listen` started that should end with it.
stops_at_once() { # what
    local what=$1 before=$(date +%s%3N) code
    kill -TERM "$pid"
    wait "$pid"
    code=$?
    local took=$(($(date +%s%3N) - before))
    pid=
    if [ "$code" -eq 0 ] && [ "$took" -lt 2500 ]; then pass "$what: stopped in $took ms"; else fail "$what: exit $code after $took ms"; fi
    check "$what: nothing for the sanitizers" sanitizers_quiet
}
gone() { ! kill -0 "$1" 2>/dev/null; }
under() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a < b) }'; } # a number, and one it should be less than

openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout "$work/good-key.pem" -out "$work/good-cert.pem" -days 2 -subj /CN=localhost -addext subjectAltName=DNS:localhost 2>/dev/null

start
is "with no connection, it's the head of one and the handler doesn't start" "head 200 0" "$(sed -n 's/^head //p' "$work/out" | sed 's/^/head /')"

# What's on the wire, byte for byte.
ask -i -H 'Last-Event-ID: 41' "$(url /wire)" >"$work/wire"
tr -d '\r' <"$work/wire" | sed -n '1,/^$/p' >"$work/head"
check "the status" says "$work/head" "HTTP/1.1 200 OK"
check "the type" says "$work/head" "Content-Type: text/event-stream"
check "no-store" says "$work/head" "Cache-Control: no-store"
check "Connection: close, since its end is what says it's over" says "$work/head" "Connection: close"
check "a date" says "$work/head" "Date: "
check "no Content-Length" bash -c "! grep -qi '^content-length' '$work/head'"
check "no Transfer-Encoding" bash -c "! grep -qi '^transfer-encoding' '$work/head'"
sed '1,/^\r$/d' "$work/wire" >"$work/body"
printf '%s\n' 'data: one line' '' 'event: note' 'id: 7' 'data: two' 'data: lines' '' 'data: cr' 'data: crlf' 'data: end' '' 'data: data: forged' 'data: ' 'data: event: forged' '' 'data: ' '' 'data: trailing' 'data: ' '' \
    ': a comment' ': event: not-a-field' '' 'event: seen' 'data: 41' '' 'event: json' 'data: {"text":"héllo"}' '' >"$work/expected"
check "every event, as it should be" cmp "$work/expected" "$work/body"
is "Last-Event-ID, when it isn't sent" "no id" "$(ask "$(url /wire)" | sed -n '/^event: seen/{n;s/^data: //p}')"

# The same through a real parser of it, with what happens when it reconnects, if there's one here. Everything in `data` comes through whole, and no field was forged.
cat >"$work/parsed-expected" <<'EOF'
["message","one line",""]
["note","two\nlines","7"]
["message","cr\ncrlf\nend","7"]
["message","data: forged\n\nevent: forged","7"]
["message","","7"]
["message","trailing\n","7"]
["seen","no id","7"]
["json","{\"text\":\"héllo\"}","7"]
["error"]
["message","one line","7"]
["note","two\nlines","7"]
["message","cr\ncrlf\nend","7"]
["message","data: forged\n\nevent: forged","7"]
["message","","7"]
["message","trailing\n","7"]
["seen","7","7"]
EOF
if command -v node >/dev/null && node --experimental-eventsource -e 'new EventSource("http://127.0.0.1:1").close()' 2>/dev/null; then
    timeout -k 5 30 node --experimental-eventsource tests/sse/eventsource.mjs "$(url /wire)" >"$work/parsed" 2>"$work/parsed-err"
    check "a real EventSource reads all of it, and reconnects with Last-Event-ID" cmp "$work/parsed-expected" "$work/parsed"
else
    skip "sse: there's no node with an EventSource, so only curl has read this"
fi
# `fetch` reads it the same, but for the error a browser fires when the connection ends.
grep -v '^\["error"\]$' "$work/parsed-expected" >"$work/read-expected"
timeout -k 5 30 "$work/reader" "$(url /wire)" >"$work/read" 2>"$work/read-err"
check "fetch's eventStream reads it as a real EventSource does" cmp "$work/read-expected" "$work/read"
check "and nothing for the sanitizers" bash -c "! grep -qE 'AddressSanitizer|LeakSanitizer|runtime error|leaked' '$work/read-err'"

# What can't be said is refused, and what came before it was said.
is "a line break in an event's name ends it" "data: before" "$(ask "$(url /bad-event)" | tr -d '\n')"
is "a line break in an id ends it" "data: before" "$(ask "$(url /bad-id)" | tr -d '\n')"
is "a panic ends it, without a 500 in the middle" "data: before" "$(ask "$(url /panics)" | tr -d '\n')"
is "and it's still answering" "0 0 0" "$(count)"

# Routes, in every place one can go.
is "a handler that returns ends it" "data: done" "$(ask "$(url /quick)" | tr -d '\n')"
is "one that says nothing has an empty response, which is still a stream's" "200 text/event-stream" "$(ask -w '%{http_code} %{content_type}' "$(url /nothing)")"
is "a plain app's" "data: plain name 0" "$(ask "$(url /plain/name)" | tr -d '\n')"
is "a path and a query" "data: general 0data: general 1" "$(ask "$(url '/rooms/general?times=2')" | tr -d '\n')"
is "a query that's wrong gets a 400, before anything's sent" "400" "$(ask -o /dev/null -w '%{http_code}' "$(url '/rooms/general?times=x')")"
is "a guard that refuses gets a 403 from it" "403" "$(ask -o /dev/null -w '%{http_code}' "$(url /guarded)")"
is "and one that doesn't" "data: for me" "$(ask -H 'X-Key: me' "$(url /guarded)" | tr -d '\n')"
is "in a group, behind its guards" "data: in a group, for me" "$(ask -H 'X-Key: me' "$(url /group/stream)" | tr -d '\n')"
is "HEAD gets the head, and doesn't start the handler" "200 text/event-stream" "$(ask -I -o /dev/null -w '%{http_code} %{content_type}' "$(url /plain/x)")"
is "a typed route's HEAD gets the head too, and doesn't start it either" "200 text/event-stream 0 0 0" "$(ask -I -o /dev/null -w '%{http_code} %{content_type}' "$(url /subscribe)") $(count)"
is "and before that, what it's refused with" "403" "$(ask -I -o /dev/null -w '%{http_code}' "$(url /guarded)")"
is "a POST isn't one" "405" "$(ask -o /dev/null -w '%{http_code}' -X POST "$(url /wire)")"

# What's sent is what the route said it would be, as JSON, unless it's text.
is "an Event is JSON, and still takes an event and an id" "$(printf 'event: note\nid: 1\ndata: {"text":"héllo"}\n\ndata: {"text":"two\\nlines"}\n\n')" "$(ask "$(url /notes)")"
is "a union of them says which by what it is" "$(printf 'data: {"text":"one"}\n\ndata: [1,2]\n\ndata: as it is\n\n')" "$(ask "$(url /either)")"
is "an Html is its markup as it is, with what was put in it escaped" "$(printf 'event: added\ndata: <li id="n-1">a &lt;b&gt; &amp; &quot;c&quot;</li>\n\ndata: <p>two\ndata: lines</p>\n\n')" "$(ask "$(url /pieces)")"

# A handler that fails before it's sent anything is answered as anything else would be, and its `defer`s run.
ask -i "$(url /room/missing)" >"$work/refused"
tr -d '\r' <"$work/refused" >"$work/refused-text"
check "a refusal is the status it says" says "$work/refused-text" "HTTP/1.1 403 Forbidden"
check "with what any other route's problem has" says "$work/refused-text" "Content-Type: application/problem+json"
check "and what it says" says "$work/refused-text" '"code":"refused"'
check "and no stream" bash -c "! grep -qi 'event-stream' '$work/refused-text'"
check "and that's the last on that connection" says "$work/refused-text" "Connection: close"
is "the next client's fine" "data: in lounge" "$(ask "$(url /room/lounge)" | tr -d '\n')"
is "one in a group" "403" "$(ask -H 'X-Key: me' -o /dev/null -w '%{http_code}' "$(url /group/room/missing)")"
is "the same over HTTP/1.0" "403" "$(ask -0 -o /dev/null -w '%{http_code}' "$(url /room/missing)")"
is "a failure that isn't for a client is a 500" "500" "$(ask -o /dev/null -w '%{http_code}' "$(url /fails-plainly)")"
check "and only standard error hears why" says "$work/err" "that's no number"
is "a panic with nothing sent yet is a 500 too" "500" "$(ask -o /dev/null -w '%{http_code}' "$(url /panics-first)")"
is "one after it's started ends it, with what came before" "200 data: before" "$(ask -w '%{http_code} ' "$(url /fails-late)" | tr -d '\n' | sed 's/^\(data: before\)200 $/200 \1/')"
check "and standard error says so" says "$work/err" "a stream failed after it had started"
is "a comment counts as starting" "200 : started" "$(ask -w '%{http_code} ' "$(url /fails-after-a-comment)" | tr -d '\n' | sed 's/^\(: started\)200 $/200 \1/')"
is "their defers ran" "3 3 0" "$(count)"

# A request with no connection never gets one, even in a handler that has one of its own.
handled_before=$(count)
is "\`handle\` on a stream in a live handler gives its head, and the handler still answers" '200 handled 200 true' "$(ask -w '%{http_code} ' "$(url /handled)" | tr -d '\n' | sed 's/^\(.*\)200 $/200 \1/')"
is "and the stream's own handler never ran" "$handled_before" "$(count)"

# Versions by a header, which a cache has to know about, on what's sent as well as what's returned.
ask -i "$(url /versioned)" >"$work/versioned"
check "a stream says what it varies by" says "$work/versioned" "Vary: X-Version"
check "and which it is" says "$work/versioned" "data: the first"
ask -i -H 'X-Version: 2' "$(url /versioned)" >"$work/versioned"
check "asked for by that" says "$work/versioned" "data: the second"
check "and its head too" says "$work/versioned" "Vary: X-Version"
check "so does its HEAD" bash -c "curl -sS -I --max-time 20 '$(url /versioned)' | grep -q 'Vary: X-Version'"
check "and only once" bash -c "test \"\$(curl -sS -I --max-time 20 '$(url /versioned)' | grep -c '^Vary')\" = 1"
is "after a request on the same connection" '"3 3 0"data: done' "$(ask "$(url /count)" "$(url /quick)" | tr -d '\n')"
is "HTTP/1.0" "data: done" "$(ask -0 "$(url /quick)" | tr -d '\n')"
is "heartbeats" ": ping: ping: ping" "$(ask "$(url /heartbeats)" | tr -d '\n')"
is "keeping a stream past its end, and using it, panics rather than reaching what's been freed" "500" "$(ask "$(url /keeps)" -o /dev/null; ask -o /dev/null -w '%{http_code}' "$(url /use-it)")"

# Two clients and a message, and one leaving.
listen "$work/a" "$(url /subscribe)"
a=$client
listen "$work/b" "$(url /subscribe)"
b=$client
check "both are there" within 5 count_is "5 3 2"
check "a client hears at once that it's connected, from a comment" within 5 says "$work/a" ": subscribed"
is "sending to them" '"sent"' "$(ask --data-binary 'hello everyone' "$(url /say)")"
check "one hears it" within 5 says "$work/a" "data: hello everyone"
check "the other does" within 5 says "$work/b" "data: hello everyone"
kill -TERM "$a"
wait "$a" 2>/dev/null
check "the one that left is noticed, with nothing to send it" within 2 count_is "5 4 1"
is "and the other still hears" '"sent"' "$(ask --data-binary 'second' "$(url /say)")"
check "what comes next" within 5 says "$work/b" "data: second"
kill -TERM "$b"
wait "$b" 2>/dev/null
check "nobody left" within 2 count_is "5 5 0"

# Coming and going leaves nothing behind.
fds() { ls "/proc/$pid/fd" | wc -l; }
fds_before=$(fds)
for _ in $(seq 1 200); do
    exec 9<>"/dev/tcp/127.0.0.1/$port"
    printf 'GET /subscribe HTTP/1.1\r\nHost: x\r\n\r\n' >&9
    IFS= read -r -t 5 _ <&9
    exec 9>&- 9<&-
done
check "200 that came and went have all finished" within 5 count_is "205 205 0"
no_more_fds() { [ "$(fds)" -le "$fds_before" ]; }
check "with their descriptors closed" within 5 no_more_fds

# Nothing to do costs nothing: no timers, and no waking up.
switches() { sed -n 's/^voluntary_ctxt_switches: *//p' "/proc/$pid/task/$pid/status"; }
waiting=()
for i in $(seq 1 100); do
    listen /dev/null "$(url /idle)"
    waiting+=("$client")
done
check "100 idle streams" within 10 count_is "305 205 0"
woke=$(switches)
sleep 2
woke=$(($(switches) - woke))
if [ "$woke" -le 2 ]; then pass "they wake it $woke times in 2 s"; else fail "they wake it $woke times in 2 s"; fi
check_idle "100 idle streams" "$pid" 2 || failures=$((failures + 1))
stops_at_once "idle streams"
is "and each handler's defer ran" "finished 305 of 305" "$(sed -n 's/^finished //p' "$work/out" | sed 's/^/finished /')"
for one in "${waiting[@]}"; do wait "$one" 2>/dev/null; done
pass "all their clients have been told"

# A client that doesn't read holds up nobody, and is let go.
READ_TIMEOUT_MS=500 start
exec 9<>"/dev/tcp/127.0.0.1/$port"
printf 'GET /flood HTTP/1.1\r\nHost: x\r\n\r\n' >&9
check "the flood has started" within 5 count_is "1 0 0"
quickest=$(ask -o /dev/null -w '%{time_total}' "$(url /count)")
check "others are answered meanwhile, in $quickest s" under "$quickest" 0.4
queued() { ss -tnH "sport = :$port" 2>/dev/null | awk '{ print $3 }' | sort -n | tail -1; }
if command -v ss >/dev/null; then
    waiting_bytes=$(queued)
    # What the kernel's asked to keep, which it doubles, and that's how much a client that doesn't read can cost.
    if [ -n "$waiting_bytes" ] && [ "$waiting_bytes" -le 300000 ]; then pass "$waiting_bytes bytes are waiting for it"; else fail "\`$waiting_bytes\` bytes are waiting for it"; fi
fi
check "it's let go once it hasn't read for the limit" within 3 count_is "1 1 0"
exec 9>&- 9<&-
# As a subscriber, where the one sending must not wait for it.
big=$work/big
head -c 1000000 /dev/zero | tr '\0' 'z' >"$big"
exec 9<>"/dev/tcp/127.0.0.1/$port"
printf 'GET /subscribe HTTP/1.1\r\nHost: x\r\n\r\n' >&9
check "a subscriber that won't read" within 5 count_is "2 1 1"
if command -v ss >/dev/null; then check "the kernel asks after a client that says nothing, in case it's gone" bash -c "ss -tnoH 'sport = :$port' | grep -q keepalive"; fi
for _ in $(seq 1 7); do
    code=$(ask -o /dev/null -w '%{http_code}' --data-binary "@$big" "$(url /say)")
    [ "$code" = 200 ] || fail "sending to it got $code"
done
pass "sending never waited for it"
check "it's dropped from the list, and its handler ends at the limit" within 5 count_is "2 2 0"
exec 9>&- 9<&-
stops_at_once "after slow clients"

# A flood, read, doesn't keep others from their turn, and many writers don't mix.
start
listen "$work/flood" --max-time 1 "$(url /flood)"
flood=$client
slowest=0
for _ in $(seq 1 10); do
    took=$(ask -o /dev/null -w '%{time_total}' "$(url /count)")
    if under "$slowest" "$took"; then slowest=$took; fi
done
wait "$flood" 2>/dev/null
check "a client reading as fast as it can leaves others a turn: at worst $slowest s" under "$slowest" 0.25
ask "$(url /two-writers)" >"$work/mixed"
is "four tasks writing to one stream don't interleave" "20 20 20 60" "$(awk '/^data: y+$/ && length($0) == 1000006 { whole++ } /^event: [0-3]$/ { named++ } /^$/ { blank++ } END { print whole, named, blank, NR }' "$work/mixed")"
stops_at_once "after a flood"

# A stream in progress when it's stopped, with workers.
start 2
listen "$work/worker" "$(url /subscribe)"
one=$client
listen "$work/worker2" "$(url /subscribe)"
two=$client
check "workers: one has its stream" within 10 says "$work/worker" ": subscribed"
check "workers: so does the other" within 10 says "$work/worker2" ": subscribed"
stops_at_once "workers"
check "workers: the clients are told" within 3 gone "$one"
check "workers: both of them" within 3 gone "$two"

# TLS. It reaches `sl_http_tls_load`, so it gets OpenSSL.
if pkg-config --exists openssl; then
    scheme=https
    start 1 "$work/good-cert.pem" "$work/good-key.pem"
    ask -i -H 'Last-Event-ID: 41' "$(url /wire)" | tr -d '\r' | sed '1,/^$/d' >"$work/body"
    # The last byte of each is the blank line that ends an event, which is on the wire as much as the rest.
    check "TLS: every event, as it should be" cmp "$work/expected" "$work/body"
    timeout -k 5 30 "$work/reader" "$(url /wire)" "$work/good-cert.pem" >"$work/read" 2>"$work/read-err"
    check "TLS: fetch's eventStream reads them, and reconnects" cmp "$work/read-expected" "$work/read"
    is "TLS: a handler that returns ends it" "data: done" "$(ask "$(url /quick)" | tr -d '\n')"
    is "TLS: a panic ends it, without a 500 in the middle" "data: before" "$(ask "$(url /panics)" | tr -d '\n')"
    listen "$work/a" "$(url /subscribe)"
    a=$client
    check "TLS: a subscriber" within 5 count_is "1 0 1"
    is "TLS: sending to it" '"sent"' "$(ask --data-binary 'hello' "$(url /say)")"
    check "TLS: it hears" within 5 says "$work/a" "data: hello"
    kill -TERM "$a"
    wait "$a" 2>/dev/null
    check "TLS: leaving is noticed" within 3 count_is "1 1 0"
    listen "$work/a" "$(url /idle)"
    a=$client
    check "TLS: a stream in progress" within 5 count_is "2 1 0"
    stops_at_once "TLS"
    check "TLS: its client is told" within 3 gone "$a"
    scheme=http
fi

# Under `--watch`: replaced at once, and what reconnects gets the next run, on the same port.
project=$work/watched
mkdir -p "$project"
cp tests/sse/watched.slop "$project/main.slop"
build/sloppy run --watch "$project/main.slop" >"$work/watch-out" 2>"$work/watch-err" &
watcher=$!
started+=("$watcher")
port=
for _ in $(seq 1 12000); do
    port=$(sed -n 's/^port //p' "$work/watch-out" | head -1)
    [ -n "$port" ] && break
    sleep 0.01
done
if [ -z "$port" ]; then
    fail "watch: the server didn't start"
    cat "$work/watch-err"
else
    listen "$work/a" "http://127.0.0.1:$port/events"
    a=$client
    check "watch: the first run" within 10 says "$work/a" "data: first run"
    sed -i 's/first run/second run/' "$project/main.slop"
    check "watch: the stream ends when it's replaced" within 60 gone "$a"
    wait "$a" 2>/dev/null
    is "watch: the next run is there, with what's asked for while it starts only waiting" "data: second run" "$(curl -sS --max-time 60 "http://127.0.0.1:$port/once" | tr -d '\n')"
    # What the compile takes doesn't count, so this comes from the old run, which knows when it was told.
    took=$(sed -n 's/^stopped in //p' "$work/watch-out" | head -1)
    if [ -n "$took" ] && [ "$took" -lt 1500 ]; then pass "watch: the old run stopped $took ms after it was told"; else fail "watch: the old run took \`$took\` to stop"; fi
    kill -TERM "$watcher"
    wait "$watcher" 2>/dev/null
fi

# `fetch`'s end, against servers of the test's own: the parser cut at every place, reconnecting, what stops it, cancelling, and its waits on a simulated clock.
timeout -k 5 600 build/sloppy test --sanitize tests/sse/client.slop >"$work/client.out" 2>&1
code=$?
if [ "$code" -eq 0 ] && grep -q '^25 passed, 0 failed' "$work/client.out" && ! grep -qE 'AddressSanitizer|LeakSanitizer|runtime error|leaked ' "$work/client.out"; then
    pass "client.slop: $(tail -1 "$work/client.out")"
else
    fail "client.slop: exit code $code, and it has to say \`25 passed, 0 failed\`"
    grep -v '^ok ' "$work/client.out" | cut -c1-400 | sed 's/^/  | /' | tail -40
fi
# The waits after failed attempts are picked from the simulated test's own generator, so a seed alone picks what it picked among all 100.
alone=$(timeout -k 5 600 build/sloppy test --sanitize --seed 7 --only "two streams" tests/sse/client.slop 2>&1 | grep '^spread: ')
among=$(grep '^spread: ' "$work/client.out" | sed -n 7p)
if [ -n "$alone" ] && [ "$alone" = "$among" ]; then pass "client.slop: seed 7 picks the same waits alone as among the rest"; else fail "client.slop: seed 7 picked \`$alone\` alone and \`$among\` among the rest"; fi

if [ "$failures" -gt 0 ]; then
    echo "FAILED tests/sse: $failures"
    sed 's/^/  | /' "$work/err" | tail -20
    exit 1
fi
echo "ok tests/sse"
