#!/usr/bin/env bash
# `import std/grpc`: the packages grpc.client and grpc.service make from a .proto. The client's own test blocks cover the wire: every scalar
# under every label, the well-known types, maps, oneofs, recursion, names that clash, every keyword rename, bytes checked against
# protobuf's encoding guide, and the malformed cases. client.slop calls a server written by hand over `import std/http`'s HTTP/2 and
# trailers: a unary answer, each way a call can fail, metadata both ways, a deadline from a Cancel arriving as grpc-timeout, and the
# three streaming shapes, cancelled and failing too. service.slop serves billing.proto and keywords.proto from what grpc.service made
# and calls them with the clients in the same packages, without TLS and over it: all four shapes, a call both ways that reads each reply
# before it sends the next and every way one can end while it's still writing, statuses and messages from handlers,
# panics, deadlines and callers going reaching the handler, metadata both ways, maxMessage, and by hand what a client can't send.
# web.slop asks a service mounted with grpcWeb by hand, over HTTP/1.1 and HTTP/2: bytes and base64, base64 cut or padded anywhere and base64
# that isn't, frames a browser doesn't send, maxMessage, replies that are only a head, streams and CORS. bounds.slop sends what one request
# could once make a server hold, wait for or say: 64 MiB to a unary rpc or to one that streams over HTTP/1.1, a head with no body after it,
# a stream that goes quiet or trickles, a unary message slower than a body or one over maxBody as slow as an upload, 20,000 starts of a
# group, a hundred callers' messages over maxBody at once, held to maxBodiesHeld, a stream to a slow handler counted a message at a time, a
# hundred prefixes with nothing after them on one connection, held to its maxBuffered, and a marker everywhere a caller chooses something,
# which must come back in no grpc-message.
# interop.go calls the same service from Go's own HTTP/2, if Go is here. With build/grpc-go, which tests/grpc/real/deps.sh fetches once,
# grpc-go's client calls real.slop's service, real.slop's client calls grpc-go's server, grpc-go calls itself to show each check is right,
# connect-go's gRPC-Web client calls real.slop's service and fails against grpc-go's, which doesn't speak it, and reflection and grpcurl
# are asked about the service; without it those are skipped, and say so. All under ASan and UBSan with leak checks, and again in
# --release, whose free lists ASan bypasses. Then the mappers' failure modes, each said with the file and line, a package made with an
# empty cache, and by builds at once with one held while it compiles, the decoders fuzzed in memory and the service fuzzed over sockets, and
# what each half costs a program that doesn't use it.
# SLOPPY_GRPC_FUZZ says how many rounds of the first fuzzer. The builds go at once and so do the parts, each with servers and files of its
# own, so the step is as long as its longest part; a part counts its failures into a file of its name and they're folded in at the end, as
# tests/h2 does.
set -u
guard_seconds=600
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
work=$PWD/build/grpc
rm -rf "$work"
mkdir -p "$work"
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$PWD/build/xdg}
export SLOPPY_CHECK_LEAKS=1

test_area="grpc"

# Everything this step starts is remembered, and stopped by the trap on any way out.
: >"$work/started"
clean_up() {
    local pid
    [ -f "$work/started" ] || return 0
    for pid in $(cat "$work/started"); do kill -KILL "$pid" 2>/dev/null; done
}
trap clean_up EXIT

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
for flavour in sanitize release; do
    build "server-$flavour" build/sloppy build "--$flavour" -o "$work/server-$flavour" tests/grpc/server.slop
    build "client-$flavour" build/sloppy build "--$flavour" -o "$work/client-$flavour" tests/grpc/client.slop
    build "service-$flavour" build/sloppy build "--$flavour" -o "$work/service-$flavour" tests/grpc/service.slop
    build "real-$flavour" build/sloppy build "--$flavour" -o "$work/real-$flavour" tests/grpc/real.slop
    build "web-$flavour" build/sloppy build "--$flavour" -o "$work/web-$flavour" tests/grpc/web.slop
    build "errors-$flavour" build/sloppy build "--$flavour" -o "$work/errors-$flavour" tests/grpc/errors.slop
    build "bounds-$flavour" build/sloppy build "--$flavour" -o "$work/bounds-$flavour" tests/grpc/bounds.slop
done
# grpc-go, its protoc plugins and grpcurl, which tests/grpc/real/deps.sh fetches once into build/grpc-go: without them, and protoc, the parts
# that test against a real implementation are skipped, and say so.
grpc_go=$PWD/build/grpc-go
real=false
if [ ! -x "$grpc_go/bin/grpcurl" ] || [ ! -x "$grpc_go/bin/protoc-gen-go" ] || [ ! -x "$grpc_go/bin/protoc-gen-go-grpc" ]; then
    skip "grpc: against grpc-go and grpcurl, as build/grpc-go isn't there: tests/grpc/real/deps.sh fetches them, once"
elif [ "$(cat "$grpc_go/tag" 2>/dev/null)" != "$(sed -n 's/^TAG="\(.*\)"$/\1/p' tests/grpc/real/deps.sh)" ]; then
    skip "grpc: against grpc-go, connect-go and grpcurl, as build/grpc-go is an older fetch than tests/grpc/real/deps.sh asks for: run it again"
elif ! command -v protoc >/dev/null || ! command -v go >/dev/null; then
    skip "grpc: against grpc-go and grpcurl, as there's no protoc or go here to build their side"
else
    real=true
    build grpc-go tests/grpc/real/build.sh
fi
# A headless Chrome and playwright-core to drive it, as site/tests has them: CHROME and PLAYWRIGHT_CORE say where, or the part is skipped.
browser_chrome=${CHROME:-}
if [ -z "$browser_chrome" ]; then
    for found in "$HOME"/.cache/ms-playwright/chromium_headless_shell-*/chrome-headless-shell-linux64/chrome-headless-shell; do
        [ -x "$found" ] && browser_chrome=$found
    done
fi
browser_driver=${PLAYWRIGHT_CORE:-$PWD/../site/node_modules/playwright-core}
browser_node=$(command -v node || true)
browser=false
if [ -z "$browser_node" ]; then
    skip "grpc: gRPC-Web from a browser, as there's no node here to drive one"
elif [ ! -x "$browser_chrome" ]; then
    skip "grpc: gRPC-Web from a browser, as there's no headless Chrome in ~/.cache/ms-playwright: CHROME names one"
elif [ ! -f "$browser_driver/package.json" ]; then
    skip "grpc: gRPC-Web from a browser, as there's no playwright-core in site/node_modules: PLAYWRIGHT_CORE names one"
else
    browser=true
    build browser build/sloppy build --sanitize -o "$work/browser" tests/grpc/browser.slop
fi
build fuzz build/sloppy build --sanitize -o "$work/fuzz" tests/grpc/fuzz.slop
build fuzz-server build/sloppy build --sanitize -o "$work/fuzz-server" tests/grpc/fuzz_server.slop
build small-client build/sloppy build --release -o "$work/small-client" tests/grpc/small-client.slop
build small-server build/sloppy build --release -o "$work/small-server" tests/grpc/small-server.slop
build small-health build/sloppy build --release -o "$work/small-health" tests/grpc/small-health.slop
build small-reflection build/sloppy build --release -o "$work/small-reflection" tests/grpc/small-reflection.slop
build small-web build/sloppy build --release -o "$work/small-web" tests/grpc/small-web.slop
# The certificate for the service over TLS, made here; without the `openssl` command that part is skipped.
tls=()
if command -v openssl >/dev/null && openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout "$work/key.pem" -out "$work/cert.pem" \
    -days 2 -subj /CN=localhost -addext "subjectAltName=DNS:localhost,IP:127.0.0.1" 2>/dev/null; then
    tls=("$work/cert.pem" "$work/key.pem")
else
    skip "grpc: the service over TLS, as there's no openssl here to make a certificate"
fi
for i in "${!builds[@]}"; do
    wait "${build_pids[$i]}" && continue
    fail "${builds[$i]} doesn't build:"$'\n'"$(head -30 "$work/build-${builds[$i]}.log" | cut -c1-400)"
    finish_tests
done

quiet() { # what it's called, then the files that mustn't have anything from the sanitizers or the leak check in them
    local what=$1
    shift
    if grep -qE 'AddressSanitizer|LeakSanitizer|runtime error|leaked ' "$@"; then
        fail "$what: the sanitizers found something"
        grep -hE 'AddressSanitizer|LeakSanitizer|runtime error|leaked ' -A 20 "$@" | head -40
    else
        pass "$what: nothing from the sanitizers or the leak check"
    fi
}

mkdir -p "$work/fails"
parts=()
part_pids=()
run_part() { # a name for its files and its failure count, then what to run
    local name=$1
    shift
    parts+=("$name")
    (
        "$@"
        echo "$failures" >"$work/fails/$name"
    ) &
    part_pids+=($!)
    echo "$!" >>"$work/started"
}
fold_parts() {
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

# A server that says its port, as `port N`, and is remembered. Sets `pid` and `port`.
start() { # a name for its files, then the command
    local name=$1
    shift
    "$@" >"$work/$name.out" 2>"$work/$name.err" &
    pid=$!
    echo "$pid" >>"$work/started"
    for _ in $(seq 1 1000); do
        grep -q '^port ' "$work/$name.out" && break
        sleep 0.01
    done
    port=$(sed -n 's/^port //p' "$work/$name.out")
}
stops() { # a name: SIGTERM ends its server cleanly
    kill -TERM "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
    local code=$?
    if [ "$code" -eq 0 ]; then pass "$1: the server stopped cleanly"; else fail "$1: the server exited $code"; tail -20 "$work/$1.err" | cut -c1-400; fi
}

# The wire, with no server: the client's test blocks.
part_blocks() {
    local flavour=$1
    # Without --release or --sanitize, as a program is built while it's written: a level of a decoder takes more stack so.
    if [ "$flavour" = debug ]; then
        build/sloppy test tests/grpc/client.slop >"$work/blocks-$flavour" 2>&1
    else
        build/sloppy test "--$flavour" tests/grpc/client.slop >"$work/blocks-$flavour" 2>&1
    fi
    local code=$?
    if [ "$code" -eq 0 ] && grep -q ', 0 failed' "$work/blocks-$flavour" && ! grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked ' "$work/blocks-$flavour"; then
        pass "$flavour: $(tail -1 "$work/blocks-$flavour")"
    else
        fail "$flavour: the round trips and the wire, exit code $code"
        grep -v '^ok ' "$work/blocks-$flavour" | cut -c1-400 | sed 's/^/  | /' | head -40
    fi
}

# The client against the server written by hand.
part_hand() {
    local flavour=$1
    start "server-$flavour" "$work/server-$flavour"
    if [ -z "$port" ]; then
        fail "$flavour: the server didn't start"
        cat "$work/server-$flavour.err"
        return
    fi
    timeout -k 5 60 "$work/client-$flavour" "$port" >"$work/calls-$flavour" 2>&1
    local code=$?
    if [ "$code" -eq 0 ] && grep -q '^grpc: every call' "$work/calls-$flavour" && ! grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked ' "$work/calls-$flavour" "$work/server-$flavour.err"; then
        pass "$flavour: $(tail -1 "$work/calls-$flavour")"
    else
        fail "$flavour: the calls against the server, exit code $code"
        cut -c1-400 "$work/calls-$flavour" | sed 's/^/  | /' | head -40
        grep -E 'AddressSanitizer|LeakSanitizer|runtime error' -A 20 "$work/server-$flavour.err" | head -40
    fi
    stops "server-$flavour"
}

# The generated service, called by the generated client and by hand, without TLS and over it.
part_service() {
    local flavour=$1
    timeout -k 5 300 "$work/service-$flavour" "${tls[@]+"${tls[@]}"}" >"$work/service-$flavour.out" 2>"$work/service-$flavour.err"
    local code=$?
    if [ "$code" -eq 0 ] && grep -q 'without TLS' "$work/service-$flavour.out" && { [ ${#tls[@]} -eq 0 ] || grep -q 'over TLS' "$work/service-$flavour.out"; }; then
        pass "$flavour: $(head -1 "$work/service-$flavour.out")$([ ${#tls[@]} -eq 0 ] || echo ", and over TLS")"
    else
        fail "$flavour: the service, exit code $code"
        cut -c1-400 "$work/service-$flavour.out" "$work/service-$flavour.err" | sed 's/^/  | /' | head -40
    fi
    quiet "$flavour: the service" "$work/service-$flavour.out" "$work/service-$flavour.err"
    # What a handler's error that isn't a grpc.Failed was, said on the server's side only.
    if grep -q "ended Unknown because this isn't a \`grpc.Failed\`: Error: a detail the caller mustn't see" "$work/service-$flavour.err"; then
        pass "$flavour: an unmapped error is said on standard error"
    else
        fail "$flavour: an unmapped error is said on standard error"
    fi
}

# A handler's error that's a union, said on the server's side by the member that's there, and nothing of it to the caller.
part_errors() {
    local flavour=$1 said="a gRPC call to SayHello failed, and it ended Unknown because this isn't a \`grpc.Failed\`:"
    timeout -k 5 60 "$work/errors-$flavour" >"$work/errors-$flavour.out" 2>"$work/errors-$flavour.err"
    local code=$?
    is "$flavour: each call ends Unknown with nothing said to the caller, exit code $code" \
        "$(printf '%s: unknown ""\n' said error quiet kinds told held deep muted carries minded linked dellinked)"$'\n'"Hello, Ada" "$(cat "$work/errors-$flavour.out")"
    is "$flavour: a union's member is named, one held as an interface by what it holds, then says its own toString, an Error's message, or its fields, cut short" \
        "$said Said: said its own words"$'\n'"$said Error: an error's message"$'\n'"$said Quiet { note: \"plain\", secret: *** }"$'\n'"$said Kinds.Gone { what: \"gone\" }"$'\n'"$said Told.Missing: told"$'\n'"$said Hidden { secret: *** }"$'\n'"$said Deep { name: \"6\", inner: Some(Deep { name: \"5\", inner: Some(…) }) }"$'\n'"$said Muted: muted"$'\n'"$said Carries { inner: leaky out-loud }"$'\n'"$said Carries { inner: minded *** }"$'\n'"$said Link: https://bob:out-loud@example.com/x"$'\n'"$said DelLink: https://bob:***@example.com/x" \
        "$(grep -v 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked ' "$work/errors-$flavour.err")"
    check "$flavour: nothing Redacted, nor what a type's own debug hides, is said" sh -c "! grep -q hunter2 '$work/errors-$flavour.err'"
    quiet "$flavour: the errors" "$work/errors-$flavour.out" "$work/errors-$flavour.err"
}

# What one request can make a server hold, wait for or say: each part of bounds.slop.
part_bounds() {
    local flavour=$1
    # The peak resident memory that 100 callers at once grow it by is held to a bound only in --release: see budgetHeld.
    BOUNDS_PEAKS=$([ "$flavour" = release ] && echo 1 || echo 0) timeout -k 5 240 "$work/bounds-$flavour" >"$work/bounds-$flavour.out" 2>"$work/bounds-$flavour.err"
    local code=$?
    if [ "$code" -eq 0 ] && grep -q '^grpc: every bound held' "$work/bounds-$flavour.out"; then
        pass "$flavour: a unary request is held to one message and a body's time, a streamed one waited for a message at a time and over HTTP/1.1 to streamBytes, many callers' messages held to maxBodiesHeld, deep messages are refused, and nothing a caller sent is said back"
    else
        fail "$flavour: the bounds, exit code $code"
        cut -c1-400 "$work/bounds-$flavour.out" "$work/bounds-$flavour.err" | sed 's/^/  | /' | head -40
    fi
    quiet "$flavour: the bounds" "$work/bounds-$flavour.out" "$work/bounds-$flavour.err"
}

# Go's own HTTP/2 calling the service, with nothing of Sloppy's in it. Go builds offline from its standard library alone, into a cache
# of the step's own.
part_interop() {
    if ! command -v go >/dev/null; then
        skip "grpc: interop with Go's HTTP/2, as there's no go here"
        return
    fi
    start interop-service "$work/service-release" serve
    if [ -z "$port" ]; then
        fail "interop: the service didn't start"
        cat "$work/interop-service.err"
        return
    fi
    mkdir -p "$XDG_CACHE_HOME/go-build"
    GOCACHE=$XDG_CACHE_HOME/go-build GOTOOLCHAIN=local GOPROXY=off GOFLAGS= GO111MODULE=off GOPATH=$work/gopath \
        timeout -k 5 240 go run tests/grpc/interop.go "$port" >"$work/interop.out" 2>&1
    local code=$?
    if [ "$code" -eq 0 ] && grep -q 'both ways at once' "$work/interop.out"; then
        pass "$(tail -1 "$work/interop.out")"
    elif grep -q 'not supported\|unknown field\|undefined: http.Protocols' "$work/interop.out"; then
        skip "grpc: interop with Go's HTTP/2, as this Go has no unencrypted HTTP/2: $(head -1 "$work/interop.out")"
    else
        fail "interop with Go's HTTP/2, exit code $code"
        cut -c1-400 "$work/interop.out" | head -20
    fi
    stops interop-service
}

# A server that says `serving` once it has said its ports, and is remembered. Sets `pid`.
serving() { # a name for its files, then the command
    local name=$1
    shift
    "$@" >"$work/$name.out" 2>"$work/$name.err" &
    pid=$!
    echo "$pid" >>"$work/started"
    for _ in $(seq 1 1000); do
        grep -q '^serving' "$work/$name.out" && return 0
        kill -0 "$pid" 2>/dev/null || break
        sleep 0.01
    done
    fail "$name didn't start"
    head -20 "$work/$name.err" | cut -c1-400
    return 1
}

# What a run of checks against the other implementation said: each `ok` line counted, each `FAIL` line failed, and `note` lines kept.
judged() { # what it was, the file, the exit code
    local line
    while IFS= read -r line; do
        case $line in
        FAIL*) fail "$1: ${line#FAIL }" ;;
        note:*) pass "$1: ${line#note: }" ;;
        esac
    done <"$2"
    if [ "$3" -eq 0 ] && grep -q 'every check passed' "$2"; then
        pass "$1: $(grep -c '^ok' "$2") checks passed"
    elif ! grep -q '^FAIL' "$2"; then
        fail "$1: exit code $3$([ "$3" -eq 124 ] && echo ", which is the time limit")"
        tail -20 "$2" | cut -c1-400
    fi
}

# grpc-go's client calling real.slop's service, without TLS and over it.
part_go_client() {
    local flavour=$1 tls_args=() port tport
    serving "real-service-$flavour" "$work/real-$flavour" serve "${tls[@]+"${tls[@]}"}" || return
    local service=$pid
    port=$(sed -n 's/^port //p' "$work/real-service-$flavour.out")
    tport=$(sed -n 's/^tls //p' "$work/real-service-$flavour.out")
    [ -n "$tport" ] && tls_args=(-tls "127.0.0.1:$tport" -cert "${tls[0]}")
    timeout -k 5 120 "$grpc_go/work/bin/client" -addr "127.0.0.1:$port" "${tls_args[@]+"${tls_args[@]}"}" >"$work/go-client-$flavour.out" 2>&1
    judged "grpc-go's client against the $flavour service" "$work/go-client-$flavour.out" $?
    pid=$service
    stops "real-service-$flavour"
    quiet "grpc-go's client against the $flavour service" "$work/real-service-$flavour.err"
}

# real.slop's client calling grpc-go's server, a server of its own for each, as their slow calls are counted by number.
part_sloppy_client() {
    local flavour=$1 ports=() cert=()
    local server_args=()
    [ ${#tls[@]} -gt 0 ] && server_args=(-cert "${tls[0]}" -key "${tls[1]}") && cert=("${tls[0]}")
    serving "go-server-$flavour" "$grpc_go/work/bin/server" "${server_args[@]+"${server_args[@]}"}" || return
    local server=$pid _ name port
    while read -r _ name port; do ports+=("$name=$port"); done < <(grep '^port ' "$work/go-server-$flavour.out")
    timeout -k 5 120 "$work/real-$flavour" call "${ports[@]}" "${cert[@]+"${cert[@]}"}" >"$work/sloppy-client-$flavour.out" 2>&1
    judged "the $flavour client against grpc-go's server" "$work/sloppy-client-$flavour.out" $?
    quiet "the $flavour client against grpc-go's server" "$work/sloppy-client-$flavour.out"
    kill -TERM "$server" 2>/dev/null
    wait "$server" 2>/dev/null
}

# gRPC-Web asked by hand, over HTTP/1.1 and HTTP/2: what a browser sends and what one doesn't, and CORS.
part_web() {
    local flavour=$1
    timeout -k 5 300 "$work/web-$flavour" >"$work/web-$flavour.out" 2>"$work/web-$flavour.err"
    local code=$?
    if [ "$code" -eq 0 ] && grep -q '^grpc-web: every call' "$work/web-$flavour.out"; then
        pass "$flavour: $(tail -1 "$work/web-$flavour.out")"
    else
        fail "$flavour: gRPC-Web by hand, exit code $code"
        cut -c1-400 "$work/web-$flavour.out" "$work/web-$flavour.err" | sed 's/^/  | /' | head -40
    fi
    quiet "$flavour: gRPC-Web by hand" "$work/web-$flavour.out" "$work/web-$flavour.err"
}

# connect-go's gRPC-Web client calling real.slop's service, over HTTP/1.1, HTTP/2 without TLS and over TLS.
part_web_client() {
    local flavour=$1 tls_args=() port tport
    serving "web-service-$flavour" "$work/real-$flavour" serve "${tls[@]+"${tls[@]}"}" || return
    local service=$pid
    port=$(sed -n 's/^port //p' "$work/web-service-$flavour.out")
    tport=$(sed -n 's/^tls //p' "$work/web-service-$flavour.out")
    [ -n "$tport" ] && tls_args=(-tls "127.0.0.1:$tport" -cert "${tls[0]}")
    timeout -k 5 120 "$grpc_go/work/bin/web" -addr "127.0.0.1:$port" "${tls_args[@]+"${tls_args[@]}"}" >"$work/web-client-$flavour.out" 2>&1
    judged "connect-go's gRPC-Web client against the $flavour service" "$work/web-client-$flavour.out" $?
    pid=$service
    stops "web-service-$flavour"
    quiet "connect-go's gRPC-Web client against the $flavour service" "$work/web-service-$flavour.err"
}

# The same client against grpc-go's server, which doesn't speak gRPC-Web: its calls have to fail, so the checks above are known to be
# gRPC-Web's.
part_web_control() {
    serving web-control "$grpc_go/work/bin/server" || return
    local server=$pid main
    main=$(sed -n 's/^port main //p' "$work/web-control.out")
    timeout -k 5 120 "$grpc_go/work/bin/web" -addr "127.0.0.1:$main" >"$work/web-control-client.out" 2>&1
    if grep -q '^FAIL HTTP/1.1: unary' "$work/web-control-client.out" && grep -q '^FAIL HTTP/2: unary' "$work/web-control-client.out"; then
        pass "connect-go's gRPC-Web client fails against grpc-go's server, which doesn't speak it"
    else
        fail "connect-go's gRPC-Web client against grpc-go's server should fail"
        head -20 "$work/web-control-client.out" | cut -c1-400
    fi
    kill -TERM "$server" 2>/dev/null
    wait "$server" 2>/dev/null
}

# grpc-go's client against grpc-go's server: the checks themselves checked, so a failure above is known to be Sloppy's.
part_go_itself() {
    serving go-itself "$grpc_go/work/bin/server" || return
    local server=$pid main mirror
    main=$(sed -n 's/^port main //p' "$work/go-itself.out")
    mirror=$(sed -n 's/^port mirror //p' "$work/go-itself.out")
    timeout -k 5 120 "$grpc_go/work/bin/client" -addr "127.0.0.1:$main" -mirror "127.0.0.1:$mirror" >"$work/go-itself-client.out" 2>&1
    judged "grpc-go's client against grpc-go's server" "$work/go-itself-client.out" $?
    kill -TERM "$server" 2>/dev/null
    wait "$server" 2>/dev/null
}

# Server reflection, asked by grpc-go's reflection client, each file checked by protobuf-go and against protoc's, and grpcurl, as a person
# would reach for it: what's there, what a service and a message are, a call from JSON with no .proto, and the health service.
part_reflection() {
    local flavour=$1 port tport
    serving "reflected-$flavour" "$work/real-$flavour" serve "${tls[@]+"${tls[@]}"}" || return
    local service=$pid
    port=$(sed -n 's/^port //p' "$work/reflected-$flavour.out")
    tport=$(sed -n 's/^tls //p' "$work/reflected-$flavour.out")
    timeout -k 5 60 "$grpc_go/work/bin/check" -addr "127.0.0.1:$port" -protoc "$grpc_go/work/cases.pb" >"$work/reflection-$flavour.out" 2>&1
    judged "reflection of the $flavour service, asked by grpc-go" "$work/reflection-$flavour.out" $?
    local out=$work/grpcurl-$flavour
    grpcurl() { timeout -k 5 30 "$grpc_go/bin/grpcurl" "$@" >"$out" 2>&1; }
    said() { # what's checked, then text that has to be in what grpcurl said last
        local what=$1 want
        shift
        for want in "$@"; do
            if ! grep -qF -- "$want" "$out"; then
                fail "$what: there's no \`$want\` in what grpcurl said"
                head -20 "$out" | cut -c1-400 | sed 's/^/  | /'
                return
            fi
        done
        pass "$what"
    }
    grpcurl -plaintext "127.0.0.1:$port" list
    is "grpcurl lists the $flavour service's services" "$(printf '%s\n' billing.BillingService grpc.health.v1.Health grpc.reflection.v1.ServerReflection interop.Mirror shapes.Shapes)" "$(cat "$out")"
    grpcurl -plaintext "127.0.0.1:$port" describe billing.BillingService
    said "grpcurl describes a service" "rpc GetInvoice ( .billing.GetInvoiceRequest ) returns ( .billing.Invoice );" "rpc Chat ( stream .billing.Note ) returns ( stream .billing.Note );"
    grpcurl -plaintext "127.0.0.1:$port" describe billing.Invoice
    said "grpcurl describes a message, with its map and its oneof" "map<string, int64> totals = 7;" "oneof payment {" ".google.protobuf.Timestamp created_at = 4;"
    grpcurl -plaintext "127.0.0.1:$port" describe
    said "grpcurl describes everything there is" "grpc.reflection.v1.ServerReflection is a service:" "grpc.health.v1.Health is a service:"
    grpcurl -plaintext -d '{"id": 7}' -H 'x-who: grpcurl' "127.0.0.1:$port" billing.BillingService/GetInvoice
    said "grpcurl calls from JSON, with no .proto" '"who": "grpcurl"' '"kind": "CARD"'
    grpcurl -plaintext "127.0.0.1:$port" grpc.health.v1.Health/Check
    said "grpcurl asks the health service" '"status": "SERVING"'
    if [ -n "$tport" ]; then
        grpcurl -cacert "${tls[0]}" "127.0.0.1:$tport" list
        said "grpcurl lists them over TLS" grpc.health.v1.Health billing.BillingService
    fi
    pid=$service
    stops "reflected-$flavour"
    quiet "reflection of the $flavour service" "$work/reflected-$flavour.err"
}

# gRPC-Web from a page in a headless Chrome, with plain `fetch` and the framing written by hand: a unary rpc and one whose replies stream, in
# bytes and in base64, from the service's own origin and from another site's under `cors`. The browser has a profile of its own in the
# step's directory and an environment of nothing but that, and reaches nothing but loopback.
part_browser() {
    start browser-service "$work/browser"
    if [ -z "$port" ]; then
        fail "gRPC-Web from a browser: the service didn't start"
        head -20 "$work/browser-service.err" | cut -c1-400
        return
    fi
    local page kind wanted='' where
    page=$(sed -n 's/^page //p' "$work/browser-service.out")
    mkdir -p "$work/browser-home"
    timeout -k 5 120 env -i HOME="$work/browser-home" PATH="$(dirname "$browser_node"):/usr/bin:/bin" SLOPPY_TEST_MARK="$SLOPPY_TEST_MARK" \
        CHROME="$browser_chrome" PLAYWRIGHT_CORE="$browser_driver" "$browser_node" tests/grpc/browser.mjs "$port" "$page" "$work/browser-profile" >"$work/browser.out" 2>&1
    local code=$?
    for where in "same origin" "another site"; do
        for kind in bytes text; do
            local type=application/grpc-web+proto
            [ "$kind" = text ] && type=application/grpc-web-text+proto
            wanted+="$where, $kind unary: 200 $type, 1 message, invoice 7 for Ada who saw a-page/none, x-head from-the-head, grpc-status 0, x-tail from-the-end"$'\n'
            wanted+="$where, $kind streaming: 200 $type, replies 1 2 3, x-stream-head watching, grpc-status 0, x-stream-trailer done"$'\n'
        done
    done
    is "a page in a headless Chrome calls a unary rpc and a stream, in bytes and in base64, from its own origin and another site's (exit $code)" "${wanted%$'\n'}" "$(cat "$work/browser.out")"
    stops browser-service
    quiet "gRPC-Web from a browser" "$work/browser-service.err"
}

# What grpc.healthDescriptors() carries, against what grpc.service makes of the file it's from.
part_descriptors() {
    build/sloppy run tests/grpc/descriptors.slop >"$work/descriptors.out" 2>&1
    local code=$?
    if [ "$code" -eq 0 ]; then pass "$(tail -1 "$work/descriptors.out")"; else fail "the health descriptor, exit code $code"; head -20 "$work/descriptors.out" | cut -c1-400; fi
}

# The mappers' failure modes, each said with where it is.
part_mapper() {
    local file said what
    while IFS='|' read -r file said what; do
        build/sloppy check "tests/grpc/$file.slop" >"$work/$file" 2>&1
        if [ $? -ne 0 ] && grep -qF "$said" "$work/$file"; then
            pass "$what"
        else
            fail "$what"
            cut -c1-400 "$work/$file" | sed 's/^/  | /' | head -10
        fi
    done <<'CASES'
broken-client|cases/broken.proto:9:1: a field's name goes here|a .proto that doesn't parse says where
unmapped-client|cases/anyfield.proto:9:3: the field `payload` is a google.protobuf.Any|a field type with no mapping says so at build time, with the file and the line
missing-client|can't read `cases/not-there.proto`|a grpc.client of a file that isn't there says so
taken-client|cases/taken.proto:6:1: the message `taken.Duration` would be called `Duration`, which the language already has|a message named as one of the language's types says so, with the file and the line
clash-service|cases/clash.proto:10:1: the service's client `clash.Shop` would be called `ShopClient`, as `clash.ShopClient` is|a grpc.service whose client's name a message has says so, with the file and the line
CASES
    if grep -q 'shopClient' "$work/clash-service"; then fail "grpc.client of the same file has no clash"; else pass "grpc.client of the same file has no clash"; fi
}

# A package grpc.client makes, made with a cache of its own that starts empty. The program that makes it has no tasks, so it doesn't build
# `http`, and includes `http.h` all the same, through grpc's extern block, which only an earlier build had written.
part_empty_cache() {
    mkdir -p "$work/empty-cache"
    XDG_CACHE_HOME=$work/empty-cache build/sloppy check tests/grpc/small-client.slop >"$work/empty-cache.out" 2>&1
    local code=$?
    if [ "$code" -eq 0 ]; then
        pass "grpc.client makes its package with an empty cache"
    else
        fail "grpc.client makes its package with an empty cache: exit code $code"
        cut -c1-400 "$work/empty-cache.out" | sed 's/^/  | /' | head -10
    fi
}

# goes with the C path: what holds the first. A strict build runs no C compiler for that program, so nothing waits, and what is left is that three at once
# in one cache each succeed.
# Builds of the program grpc.client runs, at once in a cache of their own. The first check is held as it starts compiling that program's C (see
# tests/held_cc.sh), and a second makes the same package meanwhile. A build of that program after the second then has the list of headers the
# second kept, which the first read before there was one, so the files it keeps aren't those the first is compiling. Nothing may take those from
# under the first: the third removed them, and the first's C compiler found no file. Each succeeds, whether it waits for another or not.
part_at_once() {
    local dir=$work/at-once cc="bash $PWD/tests/held_cc.sh" first second made code first_code second_code
    mkdir -p "$dir/cache"
    XDG_CACHE_HOME=$dir/cache SLOPPY_CC=$cc SLOPPY_HELD_UNTIL=$dir/go timeout 120 build/sloppy check tests/grpc/small-client.slop >"$dir/first.out" 2>&1 &
    first=$!
    echo "$first" >>"$work/started"
    for _ in $(seq 1 600); do
        [ -e "$dir/go.waiting" ] || ! kill -0 "$first" 2>/dev/null && break
        sleep 0.1
    done
    XDG_CACHE_HOME=$dir/cache SLOPPY_CC=$cc timeout 120 build/sloppy check tests/grpc/small-client.slop >"$dir/second.out" 2>&1 &
    second=$!
    echo "$second" >>"$work/started"
    # A second that waits for the first goes on once the first is let go, which the C compiler does by itself after ten seconds.
    while kill -0 "$second" 2>/dev/null && kill -0 "$first" 2>/dev/null; do sleep 0.1; done
    made=$(ls "$dir"/cache/sloppy/mapper/*/make.slop 2>/dev/null | head -1)
    XDG_CACHE_HOME=$dir/cache SLOPPY_CC=$cc timeout 120 build/sloppy build -o "$dir/made" "${made:-$dir/nothing-made.slop}" >"$dir/third.out" 2>&1
    code=$?
    : >"$dir/go"
    said() { [ "$1" -eq 0 ] || cut -c1-400 "$2" | sed 's/^/  | /' | head -10; }
    wait "$first"
    first_code=$?
    wait "$second"
    second_code=$?
    is "a check held while it builds what makes a package, as others build it, still makes it" 0 "$first_code"
    said "$first_code" "$dir/first.out"
    is "and so does one that makes the same package meanwhile" 0 "$second_code"
    said "$second_code" "$dir/second.out"
    is "and so does a build of what makes it, after that one" 0 "$code"
    said "$code" "$dir/third.out"
}

# The decoders, fuzzed in memory under the sanitizers with a time limit.
part_fuzz() {
    local seed=$RANDOM$RANDOM
    timeout 300 "$work/fuzz" "${SLOPPY_GRPC_FUZZ:-20000}" "$seed" >"$work/fuzz.out" 2>&1
    local code=$?
    if [ "$code" -eq 0 ] && grep -q '^fuzzed ' "$work/fuzz.out" && ! grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked ' "$work/fuzz.out"; then
        pass "$(tail -1 "$work/fuzz.out")"
    else
        fail "the decoders, fuzzed with seed $seed: exit code $code$([ "$code" -eq 124 ] && echo ", which is the time limit")"
        tail -30 "$work/fuzz.out" | cut -c1-400
    fi
}

# The service's side, fuzzed over sockets under the sanitizers.
part_fuzz_server() {
    local seed=$RANDOM$RANDOM
    timeout 300 "$work/fuzz-server" "${SLOPPY_GRPC_FUZZ_SERVER:-10000}" "$seed" >"$work/fuzz-server.out" 2>&1
    local code=$?
    if [ "$code" -eq 0 ] && grep -q '^fuzzed ' "$work/fuzz-server.out" && ! grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked \|panic' "$work/fuzz-server.out"; then
        pass "$(tail -1 "$work/fuzz-server.out")"
    else
        fail "the service, fuzzed with seed $seed: exit code $code$([ "$code" -eq 124 ] && echo ", which is the time limit")"
        tail -30 "$work/fuzz-server.out" | cut -c1-400
    fi
}

# What each half costs a program that doesn't use it, and one that doesn't import grpc at all.
part_costs() {
    carried build/sloppy tests/image/plain.slop "$work/plain.carries"
    check "a program that doesn't import grpc has none of it" sh -c "[ -s '$work/plain.carries' ] && ! grep -qi 'application/grpc\|BadMessage\|sl_binary' '$work/plain.carries'"
    carried build/sloppy tests/grpc/small-client.slop "$work/small-client.carries"
    check "a client has none of the server half" sh -c "[ -s '$work/small-client.carries' ] && ! grep -q 'sl_http_\|serveUnary\|grpcMethod' '$work/small-client.carries'"
    carried build/sloppy tests/grpc/small-server.slop "$work/small-server.carries"
    check "a server has none of the client half, or of fetch" sh -c "[ -s '$work/small-server.carries' ] && ! grep -q 'sl_fetch\|^fn unary$\|^fn connect$' '$work/small-server.carries'"
    # The descriptors grpc.service writes into its package are only there in a program that serves them, and so are health and reflection.
    check "a server without reflection carries no descriptors, and neither health nor reflection" sh -c "[ -s '$work/small-server.carries' ] && ! grep -q 'descriptors\|grpc.health\|ServerReflection\|CgtoZWxsby5wcm90' '$work/small-server.carries'"
    carried build/sloppy tests/grpc/small-reflection.slop "$work/small-reflection.carries"
    check "one with reflection carries its own and the package's descriptors, and nothing of health's" sh -c "grep -q 'ServerReflection' '$work/small-reflection.carries' && grep -q 'CgtoZWxsby5wcm90' '$work/small-reflection.carries' && ! grep -q 'grpc.health' '$work/small-reflection.carries'"
    check "a server mounted with grpc has none of gRPC-Web" sh -c "[ -s '$work/small-server.carries' ] && ! grep -q 'grpc-web\|grpcWeb\|webTrailers' '$work/small-server.carries'"
    carried build/sloppy tests/grpc/small-web.slop "$work/small-web.carries"
    check "one mounted with grpcWeb has it, and none of cors's code" sh -c "grep -q 'application/grpc-web' '$work/small-web.carries' && ! grep -q 'corsOf\|withCors\|preflightFor' '$work/small-web.carries'"
    pass "a small client weighs $(stat -c %s "$work/small-client") bytes and a small server $(stat -c %s "$work/small-server"), in --release"
    pass "the small server weighs $(stat -c %s "$work/small-health") bytes with the health service, $(stat -c %s "$work/small-reflection") with reflection and $(stat -c %s "$work/small-web") answering gRPC-Web"
}

for flavour in sanitize release; do
    run_part "blocks-$flavour" part_blocks "$flavour"
    run_part "hand-$flavour" part_hand "$flavour"
    run_part "service-$flavour" part_service "$flavour"
    run_part "errors-$flavour" part_errors "$flavour"
    run_part "bounds-$flavour" part_bounds "$flavour"
    run_part "web-$flavour" part_web "$flavour"
    if $real; then
        run_part "go-client-$flavour" part_go_client "$flavour"
        run_part "sloppy-client-$flavour" part_sloppy_client "$flavour"
        run_part "web-client-$flavour" part_web_client "$flavour"
    fi
done
if $real; then
    run_part go-itself part_go_itself
    run_part web-control part_web_control
    run_part reflection-sanitize part_reflection sanitize
    run_part reflection-release part_reflection release
fi
run_part blocks-debug part_blocks debug
$browser && run_part browser part_browser
run_part descriptors part_descriptors
run_part interop part_interop
run_part mapper part_mapper
run_part empty-cache part_empty_cache
run_part at-once part_at_once
run_part fuzz part_fuzz
run_part fuzz-server part_fuzz_server
run_part costs part_costs
fold_parts

rm -rf "$work"
finish_tests
