#!/usr/bin/env bash
# `import std/http` serving HTTP/2, seen from outside on loopback: curl, node's `http2`, `import std/fetch`'s own client, a client that breaks the rules or uses them to hold
# the server (hostile.c), and the same client fuzzing frames. The server runs under ASan and UBSan with leak checks, and any report fails it; node's checks run again
# against a `--release` build, as ASan bypasses the free lists. Certificates are made here, in the build directory. NODE says where node is, if it isn't on PATH.
# The parts go at once, each with a server of its own on a port of its own and files of its own: one after another the step took 47 s in a loaded suite, and this way
# it's as long as its longest part. A part counts its failures into a file of its name and folds them in at the end, as `fail` in a subshell can't reach this count.
set -u
guard_seconds=600
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
if ! pkg-config --exists openssl; then
    skip_all "tests/h2: pkg-config can't find OpenSSL"
fi
work=$PWD/build/h2
rm -rf "$work"
mkdir -p "$work"
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$PWD/build/xdg}
export SLOPPY_CHECK_LEAKS=1
test_area="h2"
cc=${SLOPPY_CC:-clang}

# Everything this step starts is remembered in one file, the parts as well as this script, for the trap to
# answer for on any way out. A pid in it may already be gone, which the kill doesn't mind.
: >"$work/started"
clean_up() {
    local pid
    for pid in $(cat "$work/started"); do kill -KILL "$pid" 2>/dev/null; done
}
trap clean_up EXIT

# The opening builds go at once, as one after another they'd be most of what isn't the parts. They share the XDG
# cache, which `compilers_can_share_a_cache` covers with eight of them filling an empty one together, and each
# keeps what it said to itself, so a failure can be shown without the logs interleaving.
builds=()
build_pids=()
build() { # what to call it, then the command that builds it
    local what=$1 p
    shift
    builds+=("$what")
    "$@" >"$work/build-$what.log" 2>&1 &
    p=$!
    build_pids+=("$p")
    echo "$p" >>"$work/started"
}
build hostile $cc -O1 -g -w -Ilib tests/h2/hostile.c lib/h2.c lib/hpack.c -o "$work/hostile"
build bench $cc -O2 -w -Ilib tests/h2/bench.c lib/h2.c lib/hpack.c -o "$work/bench" # only built, so it keeps building: see it for how to run it
build server build/sloppy build --sanitize -o "$work/server" tests/h2/server.slop
build server-release build/sloppy build --release -o "$work/server-release" tests/h2/server.slop
build client build/sloppy build --sanitize -o "$work/client" tests/h2/client.slop
build trailers build/sloppy build --sanitize -o "$work/trailers" tests/h2/trailers.slop
build plain-client build/sloppy build --sanitize -o "$work/plain-client" tests/h2/plain.slop
# What a server that doesn't ask for HTTP/2 carries: none of it. Built with a cache of its own, so that cache can be looked into.
plain_cache=$work/plain-cache
build plain env XDG_CACHE_HOME=$plain_cache build/sloppy build --release -o "$work/plain" tests/image/plain.slop
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout "$work/key.pem" -out "$work/cert.pem" -days 2 -subj /CN=localhost \
    -addext "subjectAltName=DNS:localhost,IP:127.0.0.1" 2>/dev/null || exit 1
head -c 3000000 /dev/urandom >"$work/file.bin"
export H2_FILE=$work/file.bin
node=${NODE:-$(command -v node || true)}
for i in "${!builds[@]}"; do
    wait "${build_pids[$i]}" && continue
    fail "${builds[$i]} doesn't build:"$'\n'"$(head -30 "$work/build-${builds[$i]}.log")"
    finish_tests
done
# goes with the C path: only it compiles these into the cache. What a strict build links is looked at below.
if find "$plain_cache" -name 'http_h2*' -o -name 'hpack*' -o -name 'h2.*' | grep -q .; then fail "a plain server builds HTTP/2"; else pass "a plain server doesn't build HTTP/2, or HPACK"; fi
carried build/sloppy tests/image/plain.slop "$work/plain.carries"
if [ -s "$work/plain.carries" ] && ! grep -q -E 'sl_http_h2|serveStreams' "$work/plain.carries"; then pass "a plain server has nothing of HTTP/2"; else fail "a plain server has something of HTTP/2"; fi
if LC_ALL=C grep -qaP 'Date: %s\r\nTransfer-Encoding' "$work/plain"; then fail "a plain server has trailers in it"; else pass "nor does it have trailers"; fi
if nm "$work/server" 2>/dev/null | grep -q hpack_decode; then pass "a server that asks for HTTP/2 has it"; else fail "a server that asks for HTTP/2 has it"; fi

start() { # a name for its files, the server, then its environment as NAME=value. Sets `pid`, `port`, `tport` and `oport`.
    local name=$1 server=$2
    shift 2
    env "$@" "$server" "$work/cert.pem" "$work/key.pem" >"$work/$name.out" 2>"$work/$name.err" &
    pid=$!
    echo "$pid" >>"$work/started"
    for _ in $(seq 1 1000); do
        grep -q '^oldport ' "$work/$name.out" && break
        sleep 0.01
    done
    port=$(sed -n 's/^port //p' "$work/$name.out")
    tport=$(sed -n 's/^tlsport //p' "$work/$name.out")
    oport=$(sed -n 's/^oldport //p' "$work/$name.out")
    if [ -z "$oport" ]; then
        fail "$name: the server didn't start"
        cat "$work/$name.err"
        exit 1
    fi
}
quiet() { # a name: nothing from the sanitizers in what its server said
    if grep -qE 'AddressSanitizer|LeakSanitizer|runtime error' "$work/$1.err"; then
        fail "$1: the sanitizers found something"
        grep -E 'AddressSanitizer|LeakSanitizer|runtime error' -A 30 "$work/$1.err" | head -60
    else
        pass "$1: nothing from the sanitizers"
    fi
}
stops() { # a name: SIGTERM ends it cleanly, and about at once with nothing going on
    local before=$(date +%s%3N) code
    kill -TERM "$pid"
    wait "$pid"
    code=$?
    local took=$(($(date +%s%3N) - before))
    if [ "$code" -eq 0 ] && [ "$took" -lt 3000 ]; then pass "$1: stopped cleanly in $took ms"; else fail "$1: exit $code after $took ms"; fi
}
CURL=(curl -sS --max-time 20 --cacert "$work/cert.pem")
h2c() { "${CURL[@]}" --http2-prior-knowledge "$@"; }

# A part runs in a subshell beside the others, so `fail` in it can't reach this shell's count. A part that ends
# normally writes what it counted to a file of its name; a part that ends any other way — by `exit`, or by a
# signal — writes nothing, and `fold_parts` says it by its exit code, after waiting for every part, so none is
# left running. A part's last command's status is nothing: `wait` after a kill, a test that didn't run — the
# checks all say what they found.
mkdir -p "$work/fails"
parts=()
part_pids=()
run_part() { # a name for its files and its failure count, then what to run
    local name=$1
    shift
    if ! declare -F "$1" >/dev/null; then fail "$name: there's no part of that name"; return; fi
    parts+=("$name")
    (
        "$@"
        echo "$failures" >"$work/fails/$name"
    ) &
    part_pids+=($!)
    echo "$!" >>"$work/started"
}
fold_parts() { # waits for every part, and counts here what each one wrote it had counted
    local i code counted
    for i in "${!parts[@]}"; do
        wait "${part_pids[$i]}"
        code=$?
        if [ "$code" -ne 0 ]; then
            fail "${parts[$i]}: the part ended with exit code $code"
            continue
        fi
        counted=$(cat "$work/fails/${parts[$i]}" 2>/dev/null)
        failures=$((failures + ${counted:-0}))
    done
}

part_curl() {
    start curl "$work/server"
    is "prior knowledge" "hello 127.0.0.1:$port q" "$(h2c "http://127.0.0.1:$port/?q=q")"
    is "prior knowledge is HTTP/2" "200 2" "$(h2c -o /dev/null -w '%{http_code} %{http_version}' "http://127.0.0.1:$port/")"
    is "a 205 given a body sends none, and says content-length: 0" "205 0 1" "$(h2c -D "$work/reset.head" -o /dev/null -w '%{http_code} %{size_download}' "http://127.0.0.1:$port/reset") $(grep -ci '^content-length: 0' "$work/reset.head")"
    is "HTTP/1.1 on the same port" "200 1.1" "$("${CURL[@]}" -o /dev/null -w '%{http_code} %{http_version}' "http://127.0.0.1:$port/")"
    is "over TLS, ALPN picks HTTP/2" "200 2" "$("${CURL[@]}" --http2 -o /dev/null -w '%{http_code} %{http_version}' "https://localhost:$tport/")"
    is "over TLS, a client that only offers HTTP/1.1 gets it" "200 1.1" "$("${CURL[@]}" --http1.1 -o /dev/null -w '%{http_code} %{http_version}' "https://localhost:$tport/")"
    is "a server that didn't ask for HTTP/2 refuses its preface" "000" "$(h2c -o /dev/null -w '%{http_code}' "http://127.0.0.1:$oport/" 2>/dev/null)"
    is "no Upgrade: h2c, so asking for it gets HTTP/1.1" "200 1.1" "$("${CURL[@]}" --http2 -o /dev/null -w '%{http_code} %{http_version}' "http://127.0.0.1:$port/")"
    head -c 900000 /dev/urandom >"$work/up.bin"
    check "a body both ways" cmp -s "$work/up.bin" <(h2c --data-binary @"$work/up.bin" "http://127.0.0.1:$port/echo")
    head -c 1100000 /dev/urandom >"$work/too-big.bin"
    is "over maxBody" "413" "$(h2c --data-binary @"$work/too-big.bin" -o /dev/null -w '%{http_code}' "http://127.0.0.1:$port/echo")"
    is "an upload past maxBody, read as it arrives" "parts 1 bytes 3000000" "$(h2c -F "f=@$work/file.bin" "http://127.0.0.1:$port/upload")"
    {
        printf -- '--XyZ\r\nContent-Disposition: form-data; name="f"; filename="a.bin"\r\nContent-Type: application/octet-stream\r\n\r\n'
        cat "$work/file.bin"
        printf -- '\r\n--XyZ\r\nContent-Disposition: form-data; name="g"; filename="b.bin"\r\n\r\n'
        head -c 1000000 "$work/file.bin"
        printf -- '\r\n--XyZ--\r\n'
    } >"$work/form.bin"
    is "and one of no stated length" "parts 2 bytes 4000000" "$(h2c -X POST -H 'content-type: multipart/form-data; boundary=XyZ' -T - "http://127.0.0.1:$port/upload" <"$work/form.bin")"
    is "over the upload's maxTotal" "413" "$(h2c -F "f=@$work/file.bin" -F "g=@$work/file.bin" -F "h=@$work/file.bin" -o /dev/null -w '%{http_code}' "http://127.0.0.1:$port/upload")"
    {
        for name in f g h; do
            printf -- '--XyZ\r\nContent-Disposition: form-data; name="%s"; filename="%s.bin"\r\n\r\n' "$name" "$name"
            cat "$work/file.bin"
            printf -- '\r\n'
        done
        printf -- '--XyZ--\r\n'
    } >"$work/form3.bin"
    is "and of no stated length too" "413" "$(h2c -X POST -H 'content-type: multipart/form-data; boundary=XyZ' -T - -o /dev/null -w '%{http_code}' "http://127.0.0.1:$port/upload" <"$work/form3.bin")"
    is "a big response" "5000000" "$("${CURL[@]}" --http2 "https://localhost:$tport/big?n=5000000" | wc -c | tr -d ' ')"
    check "a file, read a piece at a time" cmp -s "$work/file.bin" <("${CURL[@]}" --http2 "https://localhost:$tport/file")
    "${CURL[@]}" --http2 -v -o "$work/file-trailers.bin" "https://localhost:$tport/file-trailers" 2>"$work/file-trailers.err"
    check "a file with trailers" cmp -s "$work/file.bin" "$work/file-trailers.bin"
    # The trailers are read by node where it's here, as what -v says of HTTP/2 has none from Ubuntu 24.04's curl 8.5, and does from 8.22.
    if [ -n "$node" ]; then
        "$node" tests/h2/trailers_of.mjs "https://localhost:$tport/file-trailers" "$work/cert.pem" >"$work/file-trailers.err" 2>&1
    fi
    check "and the trailers after it" grep -q '^< x-done: yes' "$work/file-trailers.err"
    h2c -v "http://127.0.0.1:$port/trailers" >"$work/trailers.out" 2>"$work/trailers.err"
    if [ -n "$node" ]; then
        "$node" tests/h2/trailers_of.mjs "http://127.0.0.1:$port/trailers" >"$work/trailers.err" 2>&1
    fi
    check "trailers over HTTP/2" grep -q '^< grpc-status: 0' "$work/trailers.err"
    check "after the body" grep -q '^with trailers$' "$work/trailers.out"
    is "trailers over HTTP/1.1, with a chunked body" "$(printf 'e\r\nwith trailers\n\r\n0\r\ngrpc-status: 0\r\ngrpc-message: all good\r\n\r\n')" "$("${CURL[@]}" --raw "http://127.0.0.1:$port/trailers")"
    check "a body read a piece at a time" cmp -s "$work/up.bin" <(h2c --data-binary @"$work/up.bin" "http://127.0.0.1:$port/pieces")
    check "and over TLS" cmp -s "$work/up.bin" <("${CURL[@]}" --http2 --data-binary @"$work/up.bin" "https://localhost:$tport/pieces")
    check "and one of no stated length" cmp -s "$work/file.bin" <(h2c -X POST -T - "http://127.0.0.1:$port/pieces" <"$work/file.bin")
    "${CURL[@]}" --http1.1 --data-binary @"$work/file.bin" -D "$work/pieces-h1.head" -o "$work/pieces-h1.bin" "http://127.0.0.1:$port/pieces"
    check "over HTTP/1.1, one past maxBody, read a piece at a time" cmp -s "$work/file.bin" "$work/pieces-h1.bin"
    pieces_h1=$(sed -n 's/^[Xx]-[Pp]ieces: \([0-9]*\).*/\1/p' "$work/pieces-h1.head")
    if [ "${pieces_h1:-0}" -gt 1 ]; then pass "in $pieces_h1 pieces"; else fail "past maxBody over HTTP/1.1 was ${pieces_h1:-no} pieces"; fi
    check "over HTTP/1.1, a chunked one" cmp -s "$work/up.bin" <("${CURL[@]}" --http1.1 -H 'Transfer-Encoding: chunked' --data-binary @"$work/up.bin" "http://127.0.0.1:$port/pieces")
    check "over HTTP/1.1, one within maxBody" cmp -s "$work/up.bin" <("${CURL[@]}" --http1.1 --data-binary @"$work/up.bin" "http://127.0.0.1:$port/pieces")
    is "over HTTP/1.1, one past the route's maxTotal" "413" "$("${CURL[@]}" --http1.1 --data-binary @"$work/form3.bin" -o /dev/null -w '%{http_code}' "http://127.0.0.1:$port/stall")"
    is "both ways over HTTP/1.1, with the body read first" "$(printf 'data: 1: hello\n\ndata: end 1 5\n\n')" "$("${CURL[@]}" --http1.1 --data-binary hello "http://127.0.0.1:$port/chat")"
    is "a panic is a 500" "500" "$(h2c -o /dev/null -w '%{http_code}' "http://127.0.0.1:$port/panic")"
    is "cookies in two fields are one header" "a=1; b=2" "$(h2c -H 'cookie: a=1' -H 'cookie: b=2' "http://127.0.0.1:$port/cookies")"
    is "HEAD" "200 0" "$(h2c -I -o /dev/null -w '%{http_code} %{size_download}' "http://127.0.0.1:$port/")"
    is "an event stream" "$(printf 'data: event 0\n\ndata: event 1\n\ndata: event 2\n\n')" "$(h2c "http://127.0.0.1:$port/events?n=3&every=1")"
    is "behind a filter, a stream's request is still its own" "127.0.0.1 yes none" "$(h2c "http://127.0.0.1:$port/filtered")"
    is "and over HTTP/1.1" "127.0.0.1 yes none" "$("${CURL[@]}" --http1.1 "http://127.0.0.1:$port/filtered")"
    # A stream's handler runs on a task of its own, which isn't answering the request, as on master.
    is "an event stream behind a filter" "$(printf 'data: yes none\n\n')" "$(h2c "http://127.0.0.1:$port/filtered-events")"
    is "another open stream's request isn't this one's" "held 127.0.0.1 other 127.0.0.1 none" "$(h2c --parallel --parallel-max 2 "http://127.0.0.1:$port/holding" "http://127.0.0.1:$port/other" | sort | tr '\n' ' ' | sed 's/ $//')"
    urls=()
    for i in $(seq 1 200); do urls+=("http://127.0.0.1:$port/slow?ms=$((i % 40))"); done
    is "200 at once on one connection" "200" "$(h2c --parallel --parallel-max 200 "${urls[@]}" | grep -c '^slept')"
    stops curl
    quiet curl
}

part_node() {
    if [ -n "$node" ] && [ -x "$node" ]; then
        for build in server server-release; do
            start "node-$build" "$work/$build"
            if "$node" tests/h2/node.mjs "$port" "$tport" "$work/cert.pem" >"$work/node-$build.log" 2>&1; then
                pass "node's http2, against the $build: $(grep -c '^ok' "$work/node-$build.log") checks"
            else
                fail "node's http2, against the $build"
                grep -v '^ok' "$work/node-$build.log"
            fi
            stops "node-$build"
            [ "$build" = server ] && quiet "node-$build"
        done
    else
        skip "node's http2: there's no node here, and NODE doesn't say where"
    fi
}

# Bodies read a piece at a time, from node's http2: pieces of many sizes, a client that stops or resets, both ways at once, and the cap on what a connection's
# streams hold together.
part_pieces() {
    if [ -n "$node" ] && [ -x "$node" ]; then
        start pieces "$work/server" MAX_BUFFERED=4000000
        if "$node" tests/h2/pieces.mjs "$port" >"$work/node-pieces.log" 2>&1; then
            pass "node's http2 sending bodies read a piece at a time: $(grep -c '^ok' "$work/node-pieces.log") checks"
        else
            fail "node's http2 sending bodies read a piece at a time"
            grep -v '^ok' "$work/node-pieces.log"
        fi
        stops pieces
        quiet pieces
    else
        skip "node's http2 sending bodies read a piece at a time: there's no node here, and NODE doesn't say where"
    fi
}

# A handler that waits before it reads: the client gets the stream's window and no more until it does, and the rest as it reads.
part_slow-reader() {
    start slow-reader "$work/server"
    said=$(timeout 60 "$work/hostile" "$port" slow-reader)
    held_ms=$(echo "$said" | sed -n 's/^held at 262144 for \([0-9]*\) ms, status 200, 2097152 back$/\1/p')
    if [ -n "$held_ms" ] && [ "$held_ms" -ge 550 ]; then pass "a handler that reads slowly holds its client to the stream's window: $said"; else fail "a handler that reads slowly: $said"; fi
    cut_of() { h2c "http://127.0.0.1:$port/count" | sed 's/.*"cut":\([0-9]*\).*/\1/'; }
    cut_before=$(cut_of)
    is "a reset in the middle of a body" "reset sent" "$(timeout 30 "$work/hostile" "$port" reset-body)"
    is "is CutShort to the handler reading it" "$((cut_before + 1))" "$(cut_of)"
    stops slow-reader
    quiet slow-reader
}

part_fetch() {
    start fetch "$work/server"
    if "$work/client" "$tport" "$work/cert.pem" "$port" >"$work/fetch.log" 2>&1 && ! grep -q '^FAILED' "$work/fetch.log"; then
        pass "fetch's own HTTP/2: $(grep -c '^ok' "$work/fetch.log") checks"
    else
        fail "fetch's own HTTP/2"
        grep -v '^ok' "$work/fetch.log"
    fi
    stops fetch
    quiet fetch
}

# fetch without TLS, by prior knowledge: against this server, and against node's, which is HTTP/2 by prior knowledge only.
part_plain-fetch() {
    if nm "$work/plain-client" 2>/dev/null | grep -q hpack_decode; then pass "a client with \`plain: fetch.http2()\` has HTTP/2"; else fail "a client with \`plain: fetch.http2()\` has HTTP/2"; fi
    if ldd "$work/plain-client" 2>/dev/null | grep -q libssl; then fail "a client with \`plain: fetch.http2()\` links OpenSSL"; else pass "and doesn't link OpenSSL for it"; fi
    start plain-fetch "$work/server"
    if "$work/plain-client" sloppy "$port" "$oport" >"$work/plain-fetch.log" 2>&1 && ! grep -q '^FAILED' "$work/plain-fetch.log"; then
        pass "fetch's HTTP/2 without TLS: $(grep -c '^ok' "$work/plain-fetch.log") checks"
    else
        fail "fetch's HTTP/2 without TLS"
        grep -v '^ok' "$work/plain-fetch.log"
    fi
    stops plain-fetch
    quiet plain-fetch
}

part_node-plain() {
    if [ -n "$node" ] && [ -x "$node" ]; then
        "$node" tests/h2/plain.mjs >"$work/node-plain.out" 2>"$work/node-plain.err" &
        pid=$!
        echo "$pid" >>"$work/started"
        for _ in $(seq 1 1000); do
            grep -q '^port ' "$work/node-plain.out" && break
            sleep 0.01
        done
        nport=$(sed -n 's/^port //p' "$work/node-plain.out")
        if [ -z "$nport" ]; then
            fail "node's plain HTTP/2 server didn't start"
            cat "$work/node-plain.err"
        elif "$work/plain-client" node "$nport" "$(sed -n 's/^oldport //p' "$work/node-plain.out")" "$(sed -n 's/^silentport //p' "$work/node-plain.out")" >"$work/node-plain.log" 2>&1 && ! grep -q '^FAILED' "$work/node-plain.log"; then
            pass "fetch's HTTP/2 without TLS against node: $(grep -c '^ok' "$work/node-plain.log") checks"
        else
            fail "fetch's HTTP/2 without TLS against node"
            cat "$work/node-plain.log"
        fi
        kill "$pid" 2>/dev/null
        wait "$pid" 2>/dev/null
    else
        skip "fetch's HTTP/2 without TLS against node: there's no node here, and NODE doesn't say where"
    fi
}

# The same client reading trailers from node's servers, which encode them their own way.
part_node-trailers() {
    if [ -n "$node" ] && [ -x "$node" ]; then
        "$node" tests/h2/trailers.mjs "$work/cert.pem" "$work/key.pem" >"$work/node-trailers.out" 2>"$work/node-trailers.err" &
        pid=$!
        echo "$pid" >>"$work/started"
        for _ in $(seq 1 1000); do
            grep -q '^port ' "$work/node-trailers.out" && break
            sleep 0.01
        done
        ntport=$(sed -n 's/^tlsport //p' "$work/node-trailers.out")
        nport=$(sed -n 's/^port //p' "$work/node-trailers.out")
        if [ -z "$nport" ]; then
            fail "node's trailer server didn't start"
            cat "$work/node-trailers.err"
        elif "$work/trailers" "$ntport" "$work/cert.pem" "$nport" >"$work/node-trailers.log" 2>&1 && ! grep -q '^FAILED' "$work/node-trailers.log"; then
            pass "fetch reads node's trailers: $(grep -c '^ok' "$work/node-trailers.log") checks"
        else
            fail "fetch reads node's trailers"
            cat "$work/node-trailers.log"
        fi
        kill "$pid" 2>/dev/null
        wait "$pid" 2>/dev/null
    else
        skip "fetch reading node's trailers: there's no node here, and NODE doesn't say where"
    fi
}

# Each limit, against a server with a short readTimeout, while a stream on another connection goes on through all of them.
part_hostile() {
    start hostile "$work/server" READ_TIMEOUT_MS=2000
    curl -sS -N --max-time 300 --http2-prior-knowledge "http://127.0.0.1:$port/events?n=100000&every=20" >"$work/alongside.out" 2>/dev/null &
    alongside=$!
    echo "$alongside" >>"$work/started"
    hostile() { # what to do, what the server should say, and what it's checking
        local said
        said=$(timeout 60 "$work/hostile" "$port" "$1")
        case $said in
        $2) pass "$3: $said" ;;
        *) fail "$3: expected $2, got $said" ;;
        esac
        is "$3: the server's still answering" "hello 127.0.0.1:$port " "$(h2c --max-time 5 "http://127.0.0.1:$port/")"
    }
    hostile settings-flood "goaway ENHANCE_YOUR_CALM*" "a SETTINGS flood"
    hostile ping-flood "goaway ENHANCE_YOUR_CALM*" "a PING flood"
    hostile empty-data-flood "goaway ENHANCE_YOUR_CALM*" "a flood of empty DATA"
    hostile late-data "status 4* then 200" "a body still coming after the stream was answered and reset"
    hostile late-data-past-window "goaway ENHANCE_YOUR_CALM*" "a body still coming past the window it had"
    hostile late-data-two "status 200" "a body still coming for the first of two streams reset, after the second's reset"
    hostile late-data-exact "status 200" "a body still coming to the byte of the window it had, and a thousand frames past it"
    hostile data-after-end "goaway ENHANCE_YOUR_CALM*" "a body after the client ended its stream, which is reset, and then more of it"
    hostile late-data-after-its-end "goaway ENHANCE_YOUR_CALM*" "frames after the end of a body still coming for a reset stream"
    hostile late-reset-then-data "goaway ENHANCE_YOUR_CALM*" "a reset for a stream the server reset, and then a body for it"
    hostile late-window-and-reset "status 200" "a window and a reset sent for a stream the server reset, and a thousand frames that do nothing"
    hostile priority-flood "goaway ENHANCE_YOUR_CALM*" "a PRIORITY flood"
    hostile continuation-flood "goaway ENHANCE_YOUR_CALM*" "a CONTINUATION flood"
    hostile empty-continuation-flood "goaway ENHANCE_YOUR_CALM*" "a flood of empty CONTINUATIONs"
    hostile rapid-reset "goaway ENHANCE_YOUR_CALM*" "rapid reset, CVE-2023-44487"
    hostile too-many-streams "100 answered, 20 refused, as it should" "past maxStreams"
    hostile big-headers "status 431 then 200" "a header list past maxHead"
    hostile zero-window "reset CANCEL" "a window that never opens"
    hostile slow-headers "goaway ENHANCE_YOUR_CALM*" "a header block that never ends"
    hostile slow-body "status 408" "a body that never ends"
    hostile no-settings-ack "goaway SETTINGS_TIMEOUT*" "SETTINGS never acknowledged"
    hostile no-preface "goaway *" "HTTP/1.1 after the preface"
    hostile unopened-stream "goaway PROTOCOL_ERROR*" "DATA on a stream never opened"
    hostile even-stream "goaway PROTOCOL_ERROR*" "a stream a client can't open"
    hostile window-overflow "goaway FLOW_CONTROL_ERROR*" "a window past the most there can be"
    hostile bad-hpack "goaway COMPRESSION_ERROR*" "a header block that can't be decoded"
    hostile no-method "reset PROTOCOL_ERROR then status 200" "a request with no method"
    hosts() { # what the server should say, what it's checking, then the `:authority` or `-` and each `host`
        is "$2" "$1" "$(timeout 60 "$work/hostile" "$port" host "${@:3}")"
    }
    hosts "reset PROTOCOL_ERROR then status 200" "a request whose host isn't its :authority" public.example internal.example
    hosts "reset PROTOCOL_ERROR then status 200" "a request whose second host isn't its :authority" public.example public.example internal.example
    hosts "status 200 then 200" "a request whose host is its :authority" public.example public.example
    hosts "status 200 then 200" "a request whose host is its :authority in other letters" Public.Example public.example
    hosts "status 200 then 200" "a request with only a host" - public.example
    hosts "status 400 then 200" "a request with only two hosts" - public.example public.example
    targets() { # what the server should say, what it's checking, then the `:path`, the `:authority` or `-` and each `host`
        is "$2" "$1" "$(timeout 60 "$work/hostile" "$port" target "${@:3}")"
    }
    targets "status 200 then 200" "an absolute :path that names its :authority" http://public.example/ public.example
    targets "status 400 then 200" "an absolute :path that names another host than its :authority" http://public.example/ internal.example
    targets "status 400 then 200" "an absolute :path that names another host than its host" http://public.example/ - internal.example
    targets "status 400 then 200" "an absolute :path with a port its :authority hasn't" http://public.example:80/ public.example
    hostile unread "closed" "a client that reads nothing"
    check "the stream alongside went on through all of it" kill -0 "$alongside"
    events_before=$(grep -c '^data: ' "$work/alongside.out")
    sleep 0.3
    events_after=$(grep -c '^data: ' "$work/alongside.out")
    if [ "$events_after" -gt "$events_before" ] && [ "$events_before" -gt 100 ]; then pass "and it's still getting events: $events_after"; else fail "the stream alongside stopped at $events_before, then $events_after"; fi

    # A stop with a stream going: the event stream ends, as over HTTP/1.1.
    stops hostile
    wait "$alongside"
    is "the event stream alongside ended cleanly with the stop" 0 "$?"
    quiet hostile
}

# Over TLS, where OpenSSL holds a write that the socket couldn't take until it's tried again with the same bytes: a client that reads nothing is given up on
# after readTimeout, as without TLS, and fifty answers at once while the socket's full each get to their end, as the buffer they're written from grows meanwhile.
part_tls-writes() {
    if ! command -v python3 >/dev/null; then
        skip "HTTP/2 over TLS from tls_client.py: no python3"
        return
    fi
    start tls-writes "$work/server" READ_TIMEOUT_MS=2000
    is "over TLS, a client that reads nothing is given up on" "closed" "$(timeout 60 python3 -I tests/h2/tls_client.py "$tport" unread 2>&1)"
    is "over TLS, fifty answers at once to a client that waits before it reads" "50 ended" "$(timeout 60 python3 -I tests/h2/tls_client.py "$tport" slow-start 50 2>&1)"
    stops tls-writes
    quiet tls-writes
}

# A task waiting for the socket behind one that's cancelled, a header list within a maxHead as big as an int can be, and windows given back a byte at a time,
# CVE-2019-9511. The server's readTimeout is the default, so a task a cancel had left asleep would still be asleep when the check looks.
part_writers() {
    start writers "$work/server" MAX_HEAD=9223372036854775807
    said=$(timeout 60 "$work/hostile" "$port" cancelled-writer)
    case $said in
    "ended, 4000000 back in "*) pass "a task waiting for the socket behind one that's cancelled goes on: $said" ;;
    *) fail "a task waiting for the socket behind one that's cancelled: $said" ;;
    esac
    is "a header list within a maxHead that big" "status 200 then 200" "$(timeout 60 "$work/hostile" "$port" big-headers)"
    said=$(timeout 60 "$work/hostile" "$port" dribble)
    frames=$(echo "$said" | sed -n 's/^\([0-9]*\) frames for [0-9]* bytes$/\1/p')
    bytes=$(echo "$said" | sed -n 's/^[0-9]* frames for \([0-9]*\) bytes$/\1/p')
    if [ -n "$frames" ] && [ "${bytes:-0}" -gt 0 ] && [ $((frames * 1024)) -le "$bytes" ]; then pass "windows given back a byte at a time get frames of a few KB: $said"; else fail "windows given back a byte at a time: $said"; fi
    stops writers
    quiet writers
}

# What a connection holds once it's idle, after an exchange that needed bigger buffers than it starts with, over HTTP/1.1 and HTTP/2. In a `--release` build,
# as ASan's allocator keeps what's freed. Each gave back its buffers, and is about 10 KB and 15 KB, where it kept 53 KB and 161 KB before they did.
part_idle() {
    if ! command -v python3 >/dev/null; then
        skip "what an idle connection holds: no python3"
        return
    fi
    local way said bytes
    for way in h1 h2; do
        start "idle-$way" "$work/server-release"
        said=$(timeout 60 python3 -I tests/h2/idle.py "$port" "$pid" 200 "$way" 2>&1)
        bytes=$(echo "$said" | sed -n 's/^\([0-9]*\) bytes each$/\1/p')
        if [ -n "$bytes" ] && [ "$bytes" -lt 32768 ]; then pass "an idle $way connection holds $bytes bytes"; else fail "an idle $way connection holds too much: $said"; fi
        stops "idle-$way"
    done
}

# What all of a server's request bodies hold together, `maxBodiesHeld`: past it a body is refused while one that fits goes through, a body read as it comes can be
# far bigger, and what's held comes back to nothing after each way a stream can end.
part_budget() {
    start budget "$work/server" MAX_HELD=300000 MAX_BODY=250000 READ_TIMEOUT_MS=2000
    held_after() { # what ended
        local held
        for _ in $(seq 1 200); do
            held=$(h2c --max-time 5 "http://127.0.0.1:$port/held")
            [ "$held" = 0 ] && break
            sleep 0.01
        done
        is "nothing's held after $1" 0 "$held"
    }
    budget() { # what to do, what the server should say, and what ended
        local said
        said=$(timeout 60 "$work/hostile" "$port" "$1")
        case $said in
        $2) pass "$3: $said" ;;
        *) fail "$3: expected $2, got $said" ;;
        esac
        held_after "$3"
    }
    budget budget "status 503 then 200" "a body past maxBodiesHeld while another holds most of it, one that fits, and the first reset"
    is "a body that's answered" "200 4000" "$(head -c 4000 /dev/zero | h2c --max-time 10 --data-binary @- -o /dev/null -w '%{http_code} %{size_download}' "http://127.0.0.1:$port/echo")"
    held_after "a body that's answered"
    budget over-body "status 413" "a body past maxBody"
    budget panic-body "status 500" "a handler's panic"
    budget slow-body "status 408" "a body that stops coming"
    budget reset-body "reset sent" "a reset in the middle of a body read as it comes"
    budget cut-body "cut" "a connection closed in the middle of a body"
    budget goaway-body "goaway PROTOCOL_ERROR*" "a GOAWAY in the middle of a body"
    is "a body read as it comes, ten times maxBodiesHeld" "parts 1 bytes 3000000" "$(h2c --max-time 60 -F "f=@$work/file.bin" "http://127.0.0.1:$port/upload")"
    held_after "a body read as it comes"
    stops budget
    quiet budget
}

# Frames that are mostly right, each changed a little, from four clients at once. On a server of its own: the
# fuzzing doesn't need the floods to have happened, and on the hostile part's server it couldn't run beside them,
# as the frames would be hard to tell from the floods.
part_fuzz() {
    start fuzz "$work/server" READ_TIMEOUT_MS=2000
    fuzzers=()
    for seed in 1 2 3 4; do
        "$work/hostile" "$port" fuzz "$seed" "${SLOPPY_H2_FUZZ:-1000}" >"$work/fuzz-$seed.out" 2>&1 &
        fuzzers+=($!)
        echo "$!" >>"$work/started"
    done
    fuzzed=0
    for f in "${fuzzers[@]}"; do wait "$f" && fuzzed=$((fuzzed + 1)); done
    is "four fuzzing clients finished" 4 "$fuzzed"
    is "the server's still answering after them" "hello 127.0.0.1:$port " "$(h2c --max-time 5 "http://127.0.0.1:$port/")"
    stops fuzz
    quiet fuzz
}

# A stop with streams in flight: they finish, new ones on the same connection are refused, and the server's gone before its drainTimeout.
part_stop() {
    start stop "$work/server"
    urls=()
    for i in $(seq 1 20); do urls+=("http://127.0.0.1:$port/slow?ms=1500"); done
    h2c --parallel --parallel-max 20 "${urls[@]}" >"$work/in-flight.out" 2>&1 &
    client=$!
    echo "$client" >>"$work/started"
    for _ in $(seq 1 500); do
        [ "$(h2c "http://127.0.0.1:$port/count" | sed 's/.*"started":\([0-9]*\).*/\1/')" = 20 ] && break
        sleep 0.01
    done
    before=$(date +%s%3N)
    kill -TERM "$pid"
    wait "$client"
    is "streams in flight at a stop all finish" 20 "$(grep -c '^slept 1500' "$work/in-flight.out")"
    wait "$pid"
    code=$?
    took=$(($(date +%s%3N) - before))
    if [ "$code" -eq 0 ] && [ "$took" -lt 3000 ]; then pass "and the server stopped with them, in $took ms"; else fail "the server stopping with streams in flight: exit $code after $took ms"; fi
    quiet stop
}

# The parts go at once. Each starts a server of its own — a port of its own, and `$work/NAME.out` and `.err` of
# its own — and everything else they share is read-only: the certificates, `file.bin` and the binaries. The timed
# checks can't be made to lie by the rest: `stops` and the stop with streams in flight are kept to time by the
# server itself, by its SIGTERM handling, its 1500 ms handlers and the leak check at its exit, and what runs
# beside them is a dozen single-threaded clients and servers that are mostly waiting on a socket, so at nice 19
# on 24 cores every part has a core of its own.
run_part curl part_curl
run_part node part_node
run_part pieces part_pieces
run_part slow-reader part_slow-reader
run_part fetch part_fetch
run_part plain-fetch part_plain-fetch
run_part node-plain part_node-plain
run_part node-trailers part_node-trailers
run_part hostile part_hostile
run_part tls-writes part_tls-writes
run_part writers part_writers
run_part idle part_idle
run_part budget part_budget
run_part fuzz part_fuzz
run_part stop part_stop

fold_parts
finish_tests
