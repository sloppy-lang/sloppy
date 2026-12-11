#!/usr/bin/env bash
# WebSockets seen from outside: Node's own `WebSocket`, which is a browser's, for what a page sees, and a plain socket for frames a browser would never send. Handshakes that are refused,
# the protocol's rules, clients that leave, stall or don't read, and how a socket ends when the server's told to stop, alone, with workers and with TLS. It runs under ASan and UBSan with
# leak checking, and any report from them fails it.
set -u
guard_seconds=300
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
if [ "$(uname)" != Linux ]; then
    skip_all "tests/websocket: this looks in /proc"
fi
if ! command -v node >/dev/null || ! node -e 'process.exit(typeof WebSocket === "function" ? 0 : 1)'; then
    skip_all "tests/websocket: it needs Node 22 or later, for its WebSocket"
fi
work=$PWD/build/websocket
rm -rf "$work"
mkdir -p "$work"
server=$work/server
build/sloppy build --sanitize -o "$server" tests/websocket/server.slop || exit 1
client=$work/client
build/sloppy build --sanitize -o "$client" tests/websocket/client.slop || exit 1
build/sloppy build --release -o "$work/server-release" tests/websocket/server.slop || exit 1
build/sloppy build --release -o "$work/client-release" tests/websocket/client.slop || exit 1
build/sloppy build --sanitize -o "$work/ticking" tests/websocket/ticking.slop || exit 1
build/sloppy build --release -o "$work/ticking-release" tests/websocket/ticking.slop || exit 1
${SLOPPY_CC:-cc} -O2 -w -pthread -o "$work/flood" tests/websocket/flood.c || exit 1
export SLOPPY_CHECK_LEAKS=1
export READ_TIMEOUT_MS=1500
. tests/idle.sh

test_area="websocket"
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
scheme=ws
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

http() { if [ "$scheme" = wss ]; then echo https; else echo http; fi; }
count() { curl -sS --max-time 10 --cacert "$work/good-cert.pem" "$(http)://localhost:$port/count" | tr -d '"'; }
count_is() { [ "$(count)" = "$1" ]; }
# What Node's WebSocket hears, one JSON line each, joined with `|`.
browser() { # scenario
    NODE_EXTRA_CA_CERTS=$work/good-cert.pem timeout 30 node tests/websocket/browser.mjs "$scheme://localhost:$port" "$1" 2>&1 | tr '\n' '|' | sed 's/|$//'
}
# What a plain socket hears, one line each, joined with `|`.
frames() { # scenario, and anything more it takes
    local ca=
    [ "$scheme" = wss ] && ca=$work/good-cert.pem
    WSS_CA=$ca timeout 30 python3 -I tests/websocket/frames.py "$port" "$@" 2>&1 | tr '\n' '|' | sed 's/|$//'
}
# The status a handshake gets, with what else to send. A `101` is never finished by curl, which gives up after a second.
handshake() { # path, then curl's arguments
    local path=$1
    shift
    curl -s -o /dev/null --max-time 1 -w '%{http_code}' -H 'Upgrade: websocket' -H 'Connection: Upgrade' "$@" "http://127.0.0.1:$port$path"
}
ws_headers=(-H 'Sec-WebSocket-Version: 13' -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==')
sanitizers_quiet() { ! grep -qE 'AddressSanitizer|LeakSanitizer|runtime error' "$work/err"; }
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
says() { grep -qF -- "$2" "$1" 2>/dev/null; }
# What `fetch`'s end makes of it, joined with `|`, with anything a sanitizer says.
fetched() { # scenario
    local ca=()
    [ "$scheme" = wss ] && ca=("$work/good-cert.pem")
    timeout 30 "$client" "$scheme://localhost:$port" "$1" ${ca[@]+"${ca[@]}"} 2>&1 | tr '\n' '|' | sed 's/|$//'
}
# A count, once it's settled on what it should be, or what it is after 10 seconds.
counted() { # what, what it should be
    within 10 count_is "$2"
    is "$1" "$2" "$(count)"
}
# Node's WebSocket on a socket it holds open, as it goes, into a file. Sets `held`.
hold() { # file
    NODE_EXTRA_CA_CERTS=$work/good-cert.pem timeout 60 node tests/websocket/browser.mjs "$scheme://localhost:$port" hold >"$1" 2>&1 &
    held=$!
    started+=("$held")
}

openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout "$work/good-key.pem" -out "$work/good-cert.pem" -days 2 -subj /CN=localhost -addext subjectAltName=DNS:localhost 2>/dev/null

start

# What a page sees.
is "echo: messages come back in order, UTF-8 and all, and its close is answered with its code" \
    '["open",""]|["message","one"]|["message","twø"]|["message","'"$(printf 'x%.0s' $(seq 1 200))"'"]|["close",4000,"",true]' "$(browser echo)"
check "echo: the handler heard why it closed" within 5 says "$work/out" "echo closed 4000 that's all"
is "notes: JSON one way and the other" '["open",""]|["message","{\"text\":\"QUIET\"}"]|["close",1005,"",true]' "$(browser notes)"
is "notes: what isn't one closes with 1007, saying why" '["open",""]|["close",1007,"this has to be there, as text",true]' "$(browser bad-note)"
is "binary: a socket of text closes with 1003" '["open",""]|["close",1003,"this socket only takes text",true]' "$(browser binary)"
is "bytes: a socket of Bytes is binary both ways, and closes with 1003 for text" '["open",""]|["message",[1,2,3,0,255]]|["close",1003,"this socket only takes binary messages",true]' "$(browser bytes)"
is "too big: past maxBody, it's 1009, and still closes cleanly" '["open",""]|["close",1009,"",true]' "$(browser too-big)"
is "large: just under maxBody comes back whole" '["open",""]|["message",60000,true]|["close",1005,"",true]' "$(browser large)"
is "many: 2000 sent at once come back in order" '["open",""]|["heard",2000]|["close",1005,"",true]' "$(browser many)"
is "plain: a plain app's route" '["open",""]|["message","plain hi"]|["close",1005,"",true]' "$(browser plain)"
is "a path, decoded before it opens" '["open",""]|["message","in kitchen"]|["close",1005,"",true]' "$(browser room)"
is "an Err before it opens is answered as any route's, so it never opens" '["error"]' "$(browser missing)"
is "an Err after it's opened closes with 1011" '["open",""]|["message","about to fail"]|["close",1011,"",true]' "$(browser fails-late)"
check "and says so on standard error" says "$work/err" "a WebSocket failed after it had opened, so it closed with 1011: Refused"
is "a panic after it's opened closes with 1011 too" '["open",""]|["message","about to panic"]|["close",1011,"",true]' "$(browser panics)"
check "and the panic is on standard error" says "$work/err" "panic: on purpose"
is "close: a code and reason of the handler's own" '["open",""]|["message","closing"]|["close",4001,"bye now",true]' "$(browser closes)"
is "a handler with nothing to say opens and closes with 1000" '["open",""]|["close",1000,"",true]' "$(browser nothing)"
is "a subprotocol: the first offered that it speaks" '["open","chat.v1"]|["message","chat.v1"]|["close",1005,"",true]' "$(browser protocol)"
is "ticks: a handler that only sends hears that the client left from its next send" '["open",""]|["heard",3]|["close",1005,"",true]' "$(browser ticks)"
is "quiet: pings while it waits, which a page never sees" '["open",""]|["message","after a while"]|["close",1005,"",true]' "$(browser quiet)"
counted "every handler so far has finished" "7 7"

# What fetch's end sees.
is "fetch: echo" "one twø" "$(fetched echo)"
is "fetch: JSON one way and the other" QUIET "$(fetched notes)"
is "fetch: Bytes as binary messages both ways" "5 7 255" "$(fetched bytes)"
is "fetch: one task sends 2000 while another reads them" 2000 "$(fetched many)"
is "fetch: the server's own close, with its reason" "closing, nothing more, 4001 bye now" "$(fetched closes)"
is "fetch: the server's answer to its close is heard, though the block kept its thread past the second it gives it" 4005 "$(SLOPPY_WATCHDOG_MS=off fetched close-then-busy)"
is "fetch: sending on after the server's closed ends the block" "closed: the server closed the WebSocket while it was still being used" "$(fetched sends-after-close)"
is "fetch: a refusal is Declined, with what it said" 'declined 403 {"type":"about:blank","title":"Forbidden","status":403,"code":"refused","why":"no such room"}' "$(fetched declined)"
is "fetch: a route that isn't a socket is Declined too" 'declined 200 "' "$(fetched not-a-socket | cut -c1-14)"
is "fetch: only ws:// and wss://" 'bad request: a WebSocket'"'"'s URL starts with `ws://` or `wss://`' "$(fetched not-ws)"
is "fetch: a subprotocol" "chat.v1 chat.v1" "$(fetched protocol)"
is "fetch: headers go with the handshake" "hello sesame" "$(fetched guarded)"
is "fetch: large" true "$(fetched large)"
is "fetch: what isn't an In closes with 1007" "true 1007 line 1, column 1: this isn't the start of a value" "$(fetched bad-note)"
# Each server writes its port to a file of its own. The shell truncates a file for a job it starts in the background only once that job runs, so a name
# used twice could still have the last one's port in it when `test -s` looks, and then be emptied as it's read.
for lie in wrong-accept not-websocket; do
    port_file=$(mktemp "$work/liar.XXXXXX")
    python3 -I tests/websocket/liar.py "$lie" >"$port_file" &
    liar=$!
    started+=("$liar")
    within 30 test -s "$port_file" # Python can take a while to start on a loaded machine
    case $lie in
    wrong-accept) said="the answer to the key that was sent" ;;
    not-websocket) said="not to a WebSocket" ;;
    esac
    check "fetch: a server that $lie is refused" bash -c "timeout 10 '$client' ws://127.0.0.1:$(cat "$port_file") liar | grep -qF '$said'"
    wait "$liar"
done
# liar.py's servers that switch as they should, and then do what's awkward for a client: what it says after its port, and what the client printed.
switching() { # kind, scenario, and the certificate and key for TLS, if it's over TLS
    local port_file
    port_file=$(mktemp "$work/liar.XXXXXX")
    python3 -I tests/websocket/liar.py "$1" ${3:+"$3" "$4"} >"$port_file" &
    liar=$!
    started+=("$liar")
    within 30 test -s "$port_file"
    local scheme=ws ca=()
    [ -n "${3:-}" ] && scheme=wss ca=("$3")
    local said
    said=$(timeout 30 "$client" "$scheme://localhost:$(head -1 "$port_file")" "$2" ${ca[@]+"${ca[@]}"} 2>&1 | tr '\n' '|' | sed 's/|$//')
    wait "$liar"
    echo "$(sed 1d "$port_file" | tr '\n' '|')$said"
}
is "fetch: a frame bigger than there's memory for is closed with 1009, and nothing more" "close 1009|true" "$(switching huge-frame huge)"
is "fetch: a message of 4 MiB leaves nothing that big behind, and a message in fragments after it comes whole" "4194304 140000 300000 true after true" "$(switching big-message big-message)"
is "fetch: 8 MiB to a server that takes its time, taking some all along, all goes" "got 8388608|sent" "$(switching slow-reader slow-send)"
is "fetch: and over TLS, a piece at a time" "got 8388608|sent" "$(switching slow-reader slow-send "$work/good-cert.pem" "$work/good-key.pem")"
is "fetch: a server that floods it with PINGs doesn't keep other tasks from their turns" "gave way|flooded" "$(switching ping-flood ping-flood)"
is "fetch: four frames of 256 MiB, with maxBody at 1 GiB, don't keep a task that ticks every 20 ms waiting half a frame's time" "sent|1073741824 gave way" "$(switching big-frames big-frames)"

# A client faster than Python floods a server on one thread, and the server says how much it heard and the longest its task that ticks every 20 ms waited.
ticking() { # the server, its maxBody, flood's mode, seconds and size, and the most the ticker may wait, in ms, or `half` for half of a message's time in this run
    local out=$work/ticking.out t sent heard n gap each most
    : >"$out"
    "$1" "$2" >"$out" 2>"$work/ticking.err" &
    t=$!
    started+=("$t")
    within 30 grep -q '^port ' "$out"
    sent=$(timeout 60 "$work/flood" "$(sed -n 's/^port //p' "$out")" "$3" "$4" "$5" 2>&1)
    within 30 grep -q ' messages, ' "$out"
    kill -KILL "$t" 2>/dev/null
    wait "$t" 2>/dev/null
    heard=$(grep ' messages, ' "$out")
    n=${sent#sent }
    n=${n%% frames*}
    gap=${heard##*longest gap }
    gap=${gap% ms}
    each=${heard##*bytes, }
    each=${each%% ms each*}
    most=$6
    [ "$most" = half ] && most=$((each / 2))
    if grep -q 'Sanitizer\|runtime error' "$work/ticking.err"; then
        head -5 "$work/ticking.err"
    elif [ -z "$n" ] || [ "$heard" = "${heard#"$n messages, "}" ]; then
        echo "sent: $sent; heard: $heard"
    elif [ "$gap" -lt "$most" ]; then
        echo "all heard, gave way"
    else
        echo "the ticker waited $gap ms, of $each ms a message"
    fi
}
is "a server on one thread, sent frames of 256 MiB as fast as C can, with maxBody at 1 GiB, keeps a task that ticks every 20 ms waiting less than half a frame's time" "all heard, gave way" "$(ticking "$work/ticking-release" 1073741824 big 2 268435456 half)"
# Frames of 1 MB were read whole within 60 ms before the reader gave way by bytes too, so this one says only that it still is.
is "and of 1 MB, at the default maxBody" "all heard, gave way" "$(ticking "$work/ticking-release" 1048576 big 2 1000000 60)"
is "and under the sanitizers, frames of 1 MB, that come in pieces, all arrive whole" "all heard, gave way" "$(ticking "$work/ticking" 1048576 big 2 1000000 100000)"
is "and frames of 1,000 bytes, many to a write" "all heard, gave way" "$(ticking "$work/ticking" 1048576 small 2 1000 100000)"

# Handshakes.
is "a GET that isn't asking for a socket is a 426" 426 "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$port/echo")"
is "nor is a HEAD" 426 "$(curl -s -o /dev/null -I -w '%{http_code}' "http://127.0.0.1:$port/echo")"
is "a version other than 13 is a 426" 426 "$(handshake /echo -H 'Sec-WebSocket-Version: 8' -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==')"
is "a key that isn't 16 bytes is a 400" 400 "$(handshake /echo -H 'Sec-WebSocket-Version: 13' -H 'Sec-WebSocket-Key: c2hvcnQ=')"
is "a handshake that's right is a 101" 101 "$(handshake /echo "${ws_headers[@]}")"
is "and one whose Connection is two lines, the first not saying upgrade" 101 "$(curl -s -o /dev/null --max-time 1 -w '%{http_code}' -H 'Upgrade: websocket' -H 'Connection: keep-alive' -H 'Connection: Upgrade' "${ws_headers[@]}" "http://127.0.0.1:$port/echo")"
is "a page on another site is a 403" 403 "$(handshake /echo "${ws_headers[@]}" -H 'Origin: https://evil.example')"
is "and so it doesn't open" "refused HTTP/1.1 403 Forbidden" "$(frames origin-other)"
is "a page on this one opens it" opened "$(frames origin-same)"
is "a site the route lists opens it, whatever its case" "(1, b'from elsewhere')" "$(frames origin-listed)"
is "a guard refuses before it opens" 403 "$(handshake /guarded "${ws_headers[@]}")"
is "and what it gives is req.ctx" "(1, b'hello sesame')" "$(frames guarded)"
is "with handle, and no connection, it says it needs one" "handled 426" "$(curl -s "http://127.0.0.1:$port/handled" | tr -d '"')"

# The protocol's rules, as a plain socket can break them.
is "a client's frames have to be masked" "close 1002 |ended EOFError" "$(frames unmasked)"
is "nothing can set a reserved bit" "close 1002 |ended EOFError" "$(frames rsv)"
is "fragments are put back together, with a ping between them answered first" "(10, b'are you there')|(1, b'one two three')|close 1000 |ended EOFError" "$(frames fragments)"
is "large messages, each with the buffer it was read into, and what comes after one" \
    "text 65536 whole|text 5 whole|pong between|text 65536 whole|text 65536 whole|text 4 whole|text 65536 whole|text 5 whole|text 65536 whole|text 65536 whole|close 1000 |ended EOFError" "$(frames large-messages)"
is "a continuation with nothing to carry on" "close 1002 |ended EOFError" "$(frames continuation-first)"
is "a new message before the last is over" "close 1002 |ended EOFError" "$(frames interrupted)"
is "text that isn't UTF-8 is 1007" "close 1007 |ended EOFError" "$(frames bad-utf8)"
is "a character split between fragments is fine" "(1, b'\\xc3\\xb8')|close 1000 |ended EOFError" "$(frames split-utf8)"
is "a control frame over 125 bytes" "close 1002 |ended EOFError" "$(frames long-ping)"
is "a close with a code that can't be sent" "close 1002 |ended EOFError" "$(frames bad-close-code)"
is "a close with no code is answered with none" "close None |ended EOFError" "$(frames close-no-code)"
is "an opcode there isn't" "close 1002 |ended EOFError" "$(frames unknown-opcode)"
is "a length past maxBody is 1009 before anything's read" "close 1009 |ended EOFError" "$(frames huge-length)"
is "a frame a byte at a time, within readTimeout" "(1, b'dripped')|close 1000 |ended EOFError" "$(frames drip)"
is "half a frame and nothing more is 1008 after readTimeout" "close 1008 |ended EOFError" "$(frames stalled)"
is "frames sent with the handshake are still the first" "accept ['Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=']|(1, b'eager')|close 1000 |ended EOFError" "$(frames early)"
is "a client that just goes" "(1, b'and then gone')|gone" "$(frames vanish)"
settled() { local c=$(count); [ -n "$c" ] && [ "${c%% *}" = "${c#* }" ]; }
check "every handler so far has finished" within 10 settled
before=$(count)
frames slow-reader 8 >"$work/slow" &
slow=$!
started+=("$slow")
check "a client that doesn't read: its handler starts" within 5 count_is "$((${before%% *} + 1)) ${before#* }"
counted "and ends once it's sent nothing for readTimeout, while the client's still there" "$((${before%% *} + 1)) $((${before#* } + 1))"
check "the client was still there" kill -0 "$slow"
wait "$slow"
check "nothing for the sanitizers so far" sanitizers_quiet
woken=$(frames ping-while-stalled "$pid" | sed -n 's/^woken //p')
if [ -n "$woken" ] && [ "$woken" -lt 100 ]; then pass "a pong behind a send that can't go waits without looking again and again: woken $woken times in 0.8 s"; else fail "a pong behind a send that can't go: woken ${woken:-?} times in 0.8 s"; fi
check "and its handler ends once it's sent nothing for readTimeout" within 10 settled

# Open and idle: no CPU, and a stop ends it at once, telling the client it's going away.
hold "$work/held"
check "held: it's open" within 10 says "$work/held" '["open",""]'
check_idle "a server with an idle socket" "$pid" 3 && pass "an idle socket costs no CPU" || fail "an idle socket costs CPU"
stops_at_once "stopped with a socket open"
wait "$held"
is "held: the client heard 1001" '["open",""]|["close",1001,"",true]' "$(tr '\n' '|' <"$work/held" | sed 's/|$//')"
check "everything that started finished" grep -qE '^finished ([0-9]+) of \1$' "$work/out"

# Workers: separate processes, each with its own sockets.
start 2
is "workers: echo" '["open",""]|["message","one"]|["message","twø"]|["message","'"$(printf 'x%.0s' $(seq 1 200))"'"]|["close",4000,"",true]' "$(browser echo)"
is "workers: plain" '["open",""]|["message","plain hi"]|["close",1005,"",true]' "$(browser plain)"
hold "$work/held"
check "workers: held open" within 10 says "$work/held" '["open",""]'
stops_at_once "workers, with a socket open"
wait "$held"
is "workers: the client heard 1001" '["open",""]|["close",1001,"",true]' "$(tr '\n' '|' <"$work/held" | sed 's/|$//')"

# What idle sockets hold once each has had a message of 4 MiB each way: a message's buffer goes with it, on both ends, so about 33 KB a socket on each, where
# each kept 4.2 MB before. In `--release` builds, as ASan's allocator keeps what's freed.
sanitized=$server
server=$work/server-release
MAX_BODY=8388608 start
said=$(timeout 120 "$work/client-release" "ws://127.0.0.1:$port" idle-many 2>&1)
on_server=$(echo "$said" | sed -n 's/^server \([0-9-]*\) client [0-9-]*$/\1/p')
on_client=$(echo "$said" | sed -n 's/^server [0-9-]* client \([0-9-]*\)$/\1/p')
if [ -n "$on_server" ] && [ "$on_server" -lt 1000000 ]; then pass "an idle socket that had a message of 4 MiB holds $on_server bytes on the server"; else fail "an idle socket that had a message of 4 MiB, on the server: $said"; fi
if [ -n "$on_client" ] && [ "$on_client" -lt 1000000 ]; then pass "and $on_client bytes on the client"; else fail "an idle socket that had a message of 4 MiB, on the client: $said"; fi
stops_at_once "stopped with 200 sockets that had large messages"
server=$sanitized

# TLS, where a socket's reader and writers take turns at one session.
if pkg-config --exists openssl; then
    scheme=wss
    start 1 "$work/good-cert.pem" "$work/good-key.pem"
    is "wss: echo" '["open",""]|["message","one"]|["message","twø"]|["message","'"$(printf 'x%.0s' $(seq 1 200))"'"]|["close",4000,"",true]' "$(browser echo)"
    is "wss: 2000 both ways at once" '["open",""]|["heard",2000]|["close",1005,"",true]' "$(browser many)"
    is "wss: large" '["open",""]|["message",60000,true]|["close",1005,"",true]' "$(browser large)"
    is "wss: fragments and a ping" "(10, b'are you there')|(1, b'one two three')|close 1000 |ended EOFError" "$(frames fragments)"
    is "wss: broken frames" "close 1002 |ended EOFError" "$(frames unmasked)"
    is "wss: ticks" '["open",""]|["heard",3]|["close",1005,"",true]' "$(browser ticks)"
    is "wss: fetch's echo" "one twø" "$(fetched echo)"
    is "wss: fetch sends 2000 while it reads them" 2000 "$(fetched many)"
    is "wss: fetch's close" "closing, nothing more, 4001 bye now" "$(fetched closes)"
    hold "$work/held"
    check "wss: held open" within 10 says "$work/held" '["open",""]'
    stops_at_once "wss, with a socket open"
    wait "$held"
    is "wss: the client heard 1001" '["open",""]|["close",1001,"",true]' "$(tr '\n' '|' <"$work/held" | sed 's/|$//')"
    scheme=ws
else
    skip "websocket: TLS, as there's no OpenSSL"
fi

if [ "$failures" -gt 0 ]; then
    echo "FAILED tests/websocket: $failures"
    exit 1
fi
echo "ok tests/websocket"
