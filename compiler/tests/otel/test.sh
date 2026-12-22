#!/usr/bin/env bash
# `import std/otel` seen from a collector, over a real socket on loopback, built under ASan and UBSan with leak checks and then with --release. tests/otel/collector.slop reads what comes with types, so
# what's sent has to be OTLP's shape, and test_otel.sh is the same against the real one. What can go wrong with a collector is here too: not there, hanging, answering 500, and closing what was kept.
set -u
guard_seconds=900
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
if ! pkg-config --exists openssl; then
    skip_all "tests/otel: pkg-config can't find OpenSSL"
fi
work=$PWD/build/otel
rm -rf "$work"
mkdir -p "$work"
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$PWD/build/xdg}
export SLOPPY_CHECK_LEAKS=1
cc=${SLOPPY_CC:-clang}
$cc -O1 -g -w -D_GNU_SOURCE tests/otel/flaky.c -o "$work/flaky" || exit 1
build/sloppy build --release -o "$work/collector" tests/otel/collector.slop || exit 1

test_area="otel"
check() { # what, then a command that has to succeed
    local what=$1
    shift
    if "$@"; then pass "$flavour: $what"; else fail "$flavour: $what"; fi
}
is() { # what, what it should be, what it is
    if [ "$2" = "$3" ]; then pass "$flavour: $1"; else fail "$flavour: $1: expected \`$2\`, got \`$3\`"; fi
}
has() { grep -qE -- "$2" "$1"; }
has_not() { ! grep -qE -- "$2" "$1"; }
count() { grep -cE -- "$2" "$1"; } # a file, then a pattern
no_reports() { has_not "$1" 'AddressSanitizer|LeakSanitizer|runtime error|leaked '; }
within() { # seconds, then a command to keep trying
    local until_ms=$(($(date +%s%3N) + $1 * 1000))
    shift
    until "$@"; do
        [ "$(date +%s%3N)" -lt "$until_ms" ] || return 1
        sleep 0.01
    done
}
at_most() { [ "$1" -le "$2" ]; }
at_least() { [ "$1" -ge "$2" ]; }
# What a line of the collector's says, by its name: a file, the start of the line, a name.
of() { grep -m1 -F -- "$2 " "$1" | sed -nE "s/.* $3=([^ ]*).*/\1/p"; }
stat_of() { sed -nE "s/.*Stats \{.*$2: ([0-9]+).*/\1/p" "$1"; }

collecting() { # how it's to act, and what to call what it hears. Sets `got` and `endpoint`.
    got=$work/$2.got
    MODE=$1 "$work/collector" >"$got" 2>"$got.err" &
    collector=$!
    within 20 has "$got" '^port ' || fail "the collector didn't start"
    endpoint=http://127.0.0.1:$(sed -n 's/^port //p' "$got")
}
done_collecting() {
    kill -TERM "$collector"
    wait "$collector"
    check "what was sent is all as it should be" has_not "$got" '^BAD'
    has "$got" '^BAD' && grep -E '^BAD' "$got" | head -5
}

# A mutation run only needs the one that takes less time.
for flavour in ${1:-sanitized release}; do
    app=$work/app_$flavour
    how=--release
    [ "$flavour" = sanitized ] && how=--sanitize
    build/sloppy build "$how" -o "$app" tests/otel/app.slop || exit 1
    unset OTEL_EXPORTER_OTLP_ENDPOINT

    # With nothing around it, all of it only runs what it's given, and nothing's sent anywhere.
    "$app" not-running >"$work/out" 2>"$work/err"
    is "with no \`run\`: it exits as usual" 0 "$?"
    is "with no \`run\`: spans only run" "ran|no parent|" "$(tr '\n' '|' <"$work/out")"
    check "with no \`run\`: no reports" no_reports "$work/err"

    # All three, in one go, all sent at the end.
    collecting ok "basics_$flavour"
    OTEL_EXPORTER_OTLP_ENDPOINT=$endpoint "$app" basics >"$work/out" 2>"$work/err"
    is "basics: it exits as usual" 0 "$?"
    check "basics: no reports" no_reports "$work/err"
    done_collecting
    check "basics: the resource says who" has "$got" '^SPAN outer .*deployment.environment.name=test service.instance.id=[0-9a-f]{16} service.name=basics$'
    trace=$(of "$got" 'SPAN outer' trace)
    outer=$(of "$got" 'SPAN outer' span)
    entered=$(of "$got" 'SPAN entered' span)
    check "basics: it says what kind" has "$got" '^SPAN outer .*kind=4 '
    check "basics: it says it failed, and why" has "$got" '^SPAN outer .*status=2 message=it went wrong '
    check "basics: a root has no parent" has "$got" '^SPAN outer .* parent= '
    check "basics: attributes, as what they are" has "$got" '^SPAN outer .*\| noted=later ok=true order=\{id=7 site=oslo\} order.id=7 ratio=1.5 tags=\[a,b\] \|'
    is "basics: \`enter\` is under what it's in" "$outer" "$(of "$got" 'SPAN entered' parent)"
    is "basics: a span in that is under it" "$entered" "$(of "$got" 'SPAN under entered' parent)"
    is "basics: the same trace" "$trace" "$(of "$got" 'SPAN under entered' trace)"
    check "basics: \`end\` puts things back" has "$got" '^SPAN spawned '
    is "basics: a spawned task's span is under what spawned it" "$outer" "$(of "$got" 'SPAN spawned' parent)"
    is "basics: \`traceparent\` says the span it's in" "parent 00-$trace-$(of "$got" 'SPAN under entered' span)-01" "$(sed -n 's/^parent //;T;s/^/parent /p' "$work/out")"
    check "basics: a panic going through a span says so" has "$got" '^SPAN panics .*status=2 message=it panicked'
    is "basics: and comes out of it" "caught true" "$(grep '^caught' "$work/out")"
    check "basics: a span with no name is its function's" has "$got" '^SPAN charge .*status=0 '
    check "basics: one that returns \`Err\` failed, and says why" has "$got" '^SPAN charge .*status=2 message=no negative charges '
    is "basics: and gives it back" "charged 5 0" "$(grep '^charged' "$work/out")"
    check "basics: a method's is its type's" has "$got" '^SPAN Order.ship '
    shipped=$(grep '^SPAN Order.ship ' "$got" | grep -v ' status=2 ' | sed -nE 's/.* span=([^ ]*).*/\1/p')
    is "basics: a closure's is the function it's written in" "$shipped" "$(grep '^SPAN Order.ship .* status=2 ' "$got" | sed -nE 's/.* parent=([^ ]*).*/\1/p')"
    check "basics: what \`failed\` said comes before an \`Err\`" has "$got" '^SPAN refund .*status=2 message=said first '
    is "basics: a log record has its span" "$(of "$got" 'SPAN spawned' span)" "$(of "$got" 'LOG from a task' span)"
    is "basics: and its trace" "$trace" "$(of "$got" 'LOG from a task' trace)"
    check "basics: a log record's level, logger, fields, context and cause" has "$got" '^LOG site oslo has 3 left \| logger=app severity=13 text=WARN .* \| "oslo"=oslo 3=3 exception.message=why requestId=r1 \|'
    check "basics: a log record outside any span has none" has "$got" '^LOG outside any span \| logger=app severity=9 text=INFO trace= span= '
    long=$(grep -m1 '^LOG long ' "$got" | sed -E 's/^LOG long //; s/ \|.*//')
    is "basics: a value's only so long, and a character isn't cut in half" 16378 "$(printf '%s' "$long" | wc -c)"
    check "basics: a counter, with what's below 0 left out" has "$got" '^METRIC orders.placed \| sum temporality=2 monotonic=true unit=\{order\} value=3 \|  \|'
    check "basics: the same attributes in another order are the same" has "$got" '^METRIC orders.placed \| .* value=2 \| a=1 b=2 \|'
    check "basics: \`bound\`" has "$got" '^METRIC orders.placed \| .* value=4 \| site=bound \|'
    check "basics: a histogram" has "$got" '^METRIC orders.took \| histogram temporality=2 monotonic=false unit=ms value=count=1 sum=12.5 buckets=0,0,0,1,0,'
    check "basics: a histogram, with attributes" has "$got" '^METRIC orders.took \| .*value=count=1 sum=7.0 .* \| site=oslo \|'
    check "basics: which range a value falls in, with the bound in the lower one" has "$got" '^METRIC orders.fast \| .*value=count=4 sum=102.0 buckets=2,1,1 \|'
    check "basics: a gauge is the latest" has "$got" '^METRIC orders.depth \| gauge .*value=4.5 \|  \|'
    check "basics: a gauge, with attributes" has "$got" '^METRIC orders.depth \| gauge .*value=1.5 \| site=oslo \|'
    is "basics: an instrument keeps as many as it's told to, and one more for the rest" 1000 "$(count "$got" '^METRIC few.series ')"
    check "basics: and that one says so" has "$got" '^METRIC few.series \| .*value=101 \| otel.metric.overflow=true \|'
    check "basics: what's never been counted isn't sent" has_not "$got" '^METRIC never.counted'
    is "basics: all of it was sent" "0" "$(stat_of "$work/out" dropped)"
    is "basics: and said so" 14 "$(stat_of "$work/out" exported)"

    # A collector that only takes some of it is still given the rest.
    collecting no-traces "no_traces_$flavour"
    OTEL_EXPORTER_OTLP_ENDPOINT=$endpoint "$app" basics >"$work/out" 2>"$work/err"
    is "only some: it exits as usual" 0 "$?"
    done_collecting
    check "only some: what it turned down was tried" has "$got" '^RAW /v1/traces '
    check "only some: a log record still goes" has "$got" '^LOG from a task '
    check "only some: a metric still goes" has "$got" '^METRIC orders.placed '
    is "only some: what went" 4 "$(stat_of "$work/out" exported)"
    is "only some: what didn't" 10 "$(stat_of "$work/out" dropped)"

    # NaN and infinity: JSON can't say them, and they mustn't end what's sending.
    collecting ok "nan_$flavour"
    OTEL_EXPORTER_OTLP_ENDPOINT=$endpoint "$app" not-numbers >"$work/out" 2>"$work/err"
    is "NaN: it exits as usual" 0 "$?"
    check "NaN: no reports" no_reports "$work/err"
    done_collecting
    check "NaN: it carries on" has "$work/out" '^still going$'
    check "NaN: an attribute is its text" has "$got" '^SPAN nan attribute .*\| inf=inf nan=(-)?nan noted=(-)?nan \|'
    check "NaN: a later span goes" has "$got" '^SPAN afterwards '
    check "NaN: a field of a log record is its text" has "$got" '^LOG a float that isn.t one: (-)?nan '
    check "NaN: a histogram leaves it out" has "$got" '^METRIC nan.histogram \| .*value=count=1 sum=2.0 '
    check "NaN: a gauge leaves it out" has "$got" '^METRIC nan.gauge \| .*value=2.0 '
    check "NaN: an instrument with nothing else in it has nothing to send" has_not "$got" 'nan\.(only|never)'
    is "NaN: nothing was lost" 0 "$(stat_of "$work/out" dropped)"
    is "NaN: nothing failed" 0 "$(stat_of "$work/out" failures)"
    is "what's logged after \`run\` is lost, and counted" "afterwards, it's lost 1" "$(grep '^afterwards' "$work/out")"

    # Nothing that's `Redacted` reaches a collector, whichever way it's sent.
    collecting ok "secrets_$flavour"
    OTEL_EXPORTER_OTLP_ENDPOINT=$endpoint "$app" secrets >"$work/out" 2>"$work/err"
    is "secrets: it exits as usual" 0 "$?"
    done_collecting
    check "secrets: none of them, anywhere" has_not "$got" 'hunter2'
    check "secrets: nor the collector's key, on our side" has_not "$work/out" 'the-collector-key'
    check "secrets: which got there" has "$got" '^KEY the-collector-key$'
    check "secrets: in a log record" has "$got" '^LOG signing in: \*\*\* Login \{ user: "ada", password: \*\*\* \} \|'
    check "secrets: in its fields" has "$got" '^LOG signing in: .*login=\{password=\*\*\* user=ada\} secret=\*\*\*'
    check "secrets: in its context and cause" has "$got" '^LOG in a context .*exception.message=\*\*\* who=\{password=\*\*\* user=ada\}'
    check "secrets: on a span" has "$got" '^SPAN a span .*message=failed: \*\*\* .*login=\{password=\*\*\* user=ada\} many=\[\*\*\*\] noted=\{password=\*\*\* user=ada\} secret=\*\*\*'
    check "secrets: on a counter" has "$got" '^METRIC secret.counter \| .*login=\{password=\*\*\* user=ada\} secret=\*\*\*'
    check "secrets: on a histogram" has "$got" '^METRIC secret.histogram \| .*secret=\*\*\*'
    check "secrets: on a gauge" has "$got" '^METRIC secret.gauge \| .*secret=\*\*\*'
    check "secrets: on the resource" has "$got" 'resource.secret=\*\*\*'

    # A collector that's fine, and each way it can't be. Nothing here costs a task any more than the first, and what's lost is counted, and said once.
    late_limit=60
    [ "$flavour" = sanitized ] && late_limit=250
    steady() { # what to call it, how the collector acts or `dead`
        local name=$1 mode=$2
        if [ "$mode" = dead ]; then
            endpoint=http://127.0.0.1:1
        else
            collecting "$mode" "steady_${name}_$flavour"
        fi
        OTEL_EXPORTER_OTLP_ENDPOINT=$endpoint "$app" steady "$name" 1500 >"$work/out" 2>"$work/err"
        is "$name: it exits as usual" 0 "$?"
        check "$name: no reports" no_reports "$work/err"
        late=$(sed -n 's/^late by \([0-9]*\) ms.*/\1/p' "$work/out")
        ending=$(sed -n 's/^ending took \([0-9]*\) ms/\1/p' "$work/out")
        dropped=$(stat_of "$work/out" dropped)
        exported=$(stat_of "$work/out" exported)
        echo "  $name: late by $late ms at worst, the end took $ending ms, $exported sent and $dropped lost, $(stat_of "$work/out" failures) requests failed"
        check "$name: a task is only ever so late" at_most "${late:-99999}" "$late_limit"
        if [ "$mode" != dead ]; then
            # A collector that hangs is still hanging by now, as all it's doing is sleeping.
            kill -KILL "$collector"
            wait "$collector" 2>/dev/null
            check "$name: what was sent is as it should be" has_not "$got" '^BAD'
        fi
    }
    steady fine ok
    is "fine: nothing's lost" 0 "$dropped"
    is "fine: nothing failed" 0 "$(stat_of "$work/out" failures)"
    check "fine: spans and log records went" at_least "$exported" 100
    check "fine: nothing's said" has_not "$work/err" 'otel:'
    check "fine: its check passes" has "$work/out" '^check: ok$'
    check "fine: the end doesn't take long" at_most "$ending" 300
    is "fine: every span" "$(count "$got" '^SPAN work ')" "$(count "$got" '^LOG working ')"
    steady dead dead
    check "dead: what's lost is counted" at_least "$dropped" 100
    is "dead: and nothing went" 0 "$exported"
    is "dead: it's said once a minute" 1 "$(count "$work/err" '^otel: ')"
    check "dead: which says why" has "$work/err" '^otel: 127.0.0.1:1 refused the connection'
    check "dead: its check says so too" has "$work/out" '^check: the collector isn.t taking what it.s sent: 127.0.0.1:1 refused the connection\. [0-9]+ spans and log records lost so far$'
    check "dead: the end doesn't take long" at_most "$ending" 300
    steady refusing fail
    check "500: what's lost is counted" at_least "$dropped" 100
    is "500: and nothing went" 0 "$exported"
    is "500: it's said once a minute" 1 "$(count "$work/err" '^otel: ')"
    check "500: which says why" has "$work/err" '^otel: http://127.0.0.1:[0-9]+/v1/(traces|logs|metrics) answered 500'
    check "500: it was tried" has "$got" '^RAW /v1/traces '
    check "500: its check says so" has "$work/out" '^check: the collector isn.t taking what it.s sent: http://127.0.0.1:[0-9]+/v1/(traces|logs|metrics) answered 500\. '
    steady hanging hang
    check "hanging: what's lost is counted" at_least "$dropped" 100
    is "hanging: and nothing went" 0 "$exported"
    check "hanging: the end only waits so long" at_most "$ending" 3500

    # With nothing giving way, a queue is what it holds, and all that happens to the rest is that they're counted.
    collecting ok "flood_$flavour"
    OTEL_EXPORTER_OTLP_ENDPOINT=$endpoint "$app" flood flood 1000 >"$work/out" 2>"$work/err"
    is "flood: it exits as usual" 0 "$?"
    check "flood: no reports" no_reports "$work/err"
    done_collecting
    is "flood: what the queue holds goes" 16 "$(count "$got" '^SPAN flood ')"
    is "flood: and that's counted" 16 "$(stat_of "$work/out" exported)"
    is "flood: the rest are lost, and counted" 984 "$(stat_of "$work/out" dropped)"
    echo "  flood: $(grep '^each' "$work/out")"

    # A connection that was kept and has gone: sent again, as a POST isn't by itself, and nothing's lost.
    "$work/flaky" >"$work/flaky.out" &
    flaky=$!
    within 20 has "$work/flaky.out" '^port '
    OTEL_EXPORTER_OTLP_ENDPOINT=http://127.0.0.1:$(sed -n 's/^port //p' "$work/flaky.out") "$app" again >"$work/out" 2>"$work/err"
    is "a kept connection gone: it exits as usual" 0 "$?"
    kill -KILL "$flaky"
    wait "$flaky" 2>/dev/null
    check "a kept connection gone: it happened" has "$work/flaky.out" '^closed on it$'
    is "a kept connection gone: nothing's lost" 0 "$(stat_of "$work/out" dropped)"
    is "a kept connection gone: nothing failed" 0 "$(stat_of "$work/out" failures)"
    is "a kept connection gone: everything went" 4 "$(stat_of "$work/out" exported)"

    # Told to stop, with what comes after that sent too.
    collecting ok "waiting_$flavour"
    : >"$work/out" # before it starts, or what a server before it said is read as this one's
    OTEL_EXPORTER_OTLP_ENDPOINT=$endpoint "$app" waiting >"$work/out" 2>"$work/err" &
    pid=$!
    within 20 has "$work/out" '^ready$' || fail "it didn't start"
    kill -TERM "$pid"
    wait "$pid"
    is "stopping: it exits as usual" 0 "$?"
    done_collecting
    check "stopping: what came before" has "$got" '^SPAN before stopping '
    check "stopping: what came after" has "$got" '^SPAN after stopping '
    check "stopping: no reports" no_reports "$work/err"

    collecting ok "panicking_$flavour"
    OTEL_EXPORTER_OTLP_ENDPOINT=$endpoint "$app" panicking >"$work/out" 2>"$work/err"
    is "a panic: it still ends as one" 101 "$?"
    done_collecting
    check "a panic: what came before still goes" has "$got" '^SPAN before the panic '

    # A server, from outside.
    ask() { curl -sS --noproxy '*' --max-time 20 -o /dev/null -w '%{http_code}' "$@"; }
    collecting ok "server_$flavour"
    : >"$work/out" # before it starts, or what a server before it said is read as this one's
    OTEL_EXPORTER_OTLP_ENDPOINT=$endpoint "$app" server >"$work/out" 2>"$work/err" &
    pid=$!
    within 30 has "$work/out" '^port ' || fail "the server didn't start"
    base=http://127.0.0.1:$(sed -n 's/^port //p' "$work/out")
    is "server: a typed route" 200 "$(ask "$base/open")"
    is "server: with a guard" 200 "$(ask -H 'X-Who: ada' "$base/users/7")"
    is "server: what the guard refuses" 401 "$(ask "$base/users/7")"
    is "server: what won't decode" 400 "$(ask -H 'X-Who: ada' "$base/users/notanumber")"
    is "server: a group" 201 "$(ask -H 'X-Who: ada' -d '{"name":"x"}' "$base/orders")"
    is "server: a plain route" 200 "$(ask "$base/plain/ada")"
    is "server: and one over HTTP/2" 200 "$(ask --http2-prior-knowledge "$base/plain/two")"
    is "server: a panic" 500 "$(ask "$base/boom")"
    is "server: what matches nothing" 404 "$(ask "$base/nope/1")"
    is "server: a method that isn't there" 405 "$(ask -X DELETE "$base/open")"
    is "server: a method that isn't one" 405 "$(ask -X BREW "$base/open")"
    is "server: another's trace" 200 "$(ask -H 'traceparent: 00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01' "$base/plain/parented")"
    is "server: one that isn't sampled" 200 "$(ask -H 'traceparent: 00-1af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-00' "$base/plain/unsampled")"
    is "server: one that can't be read" 200 "$(ask -H 'traceparent: 00-XXf7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01' "$base/plain/unreadable")"
    is "server: one with half a character where it would be cut" 200 "$(ask -H 'traceparent: 00-2af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-é' "$base/plain/half")"
    is "server: a request id" 200 "$(ask -H 'X-Request-Id: abc-123' "$base/open")"
    is "server: one that can't be logged" 200 "$(ask -H 'X-Request-Id: no spaces here' "$base/open")"
    is "server: asking another server" 200 "$(ask -H 'X-Who: ada' "$base/upstream")"
    is "server: asking one that isn't there" 200 "$(ask -H 'X-Who: ada' "$base/nobody")"
    is "server: sending another a body made in pieces" 200 "$(ask -H 'X-Who: ada' "$base/pieces-out")"
    is "server: a WebSocket, from here" 200 "$(ask -H 'X-Who: ada' "$base/socket-out")"
    is "server: too much of a head" 431 "$(ask -H "X-Big: $(head -c 100000 /dev/zero | tr '\0' a)" "$base/open")"
    is "server: a target that can't be one" 400 "$(ask --request-target 'nope' "$base/open")"
    is "server: a health route" 200 "$(ask "$base/livez")"
    is "server: one that's traced" 200 "$(ask "$base/seen")"
    is "server: one with a check that fails" 503 "$(ask "$base/unready")"
    is "server: and still does" 503 "$(ask "$base/unready")"

    # A WebSocket is its span's answer as it opens, as a stream's is, and not whatever the route says once it's closed.
    curl -sS -N --noproxy '*' --max-time 60 -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' "$base/socket" >"$work/socket" 2>/dev/null &
    client=$!
    check "server: a WebSocket's span goes while it's open" within 20 has "$got" '^SPAN GET /socket .* parent= .*http.response.status_code=101 http.route=/socket network.protocol.version=1.1 sloppy.http.stream=true'
    kill -TERM "$client"
    wait "$client" 2>/dev/null

    # A stream is its span's answer, and that's sent while it's still going.
    curl -sS -N --noproxy '*' --max-time 60 "$base/events" >"$work/stream" 2>/dev/null &
    client=$!
    check "server: a stream's span goes while it's open" within 20 has "$got" '^SPAN GET /events .*http.response.status_code=200 http.route=/events network.protocol.version=1.1 sloppy.http.stream=true'
    check "server: what's in it is in that trace" has "$got" "^LOG the stream is open .*trace=$(of "$got" 'SPAN GET /events' trace) "
    kill -TERM "$client"
    wait "$client" 2>/dev/null
    # One that's refused before it's sent anything has that for its answer, as any other route's would be.
    is "server: a stream that's refused" 401 "$(ask "$base/no-events")"
    check "server: its span says so" within 20 has "$got" '^SPAN GET /no-events .*http.response.status_code=401 http.route=/no-events'
    check "server: and that it isn't a stream" bash -c "! grep -q '^SPAN GET /no-events .*sloppy.http.stream' '$got'"

    kill -TERM "$pid"
    wait "$pid"
    is "server: it stops as usual" 0 "$?"
    check "server: no reports" no_reports "$work/err"
    check "server: it said so" has "$work/out" '^stopped$'
    done_collecting
    check "server: a health route has no span, metric or access log" has_not "$got" '/livez|^(SPAN|METRIC|LOG GET) .*/unready'
    check "server: unless it's traced" has "$got" '^SPAN GET /seen .*http.response.status_code=200 http.route=/seen '
    is "server: a check that fails is logged once, however often it's asked" 1 "$(count "$got" '^LOG `mail` on /unready is failing: Refused \| logger=http.health severity=13 ')"
    check "server: a span, called what matched, with what was asked" has "$got" '^SPAN GET /users/:id .*kind=2 status=0 .*http.request.method=GET http.response.status_code=200 http.route=/users/:id network.protocol.version=1.1 url.path=/users/7 url.scheme=http '
    check "server: what's refused" has "$got" '^SPAN GET /users/:id .*status=0 .*http.response.status_code=401 '
    check "server: what won't decode says so" has "$got" '^SPAN GET /users/:id .*http.response.status_code=400 .*url.path=/users/notanumber'
    check "server: a group's has all of its path" has "$got" '^SPAN POST /orders .*http.response.status_code=201 http.route=/orders '
    check "server: a plain route's" has "$got" '^SPAN GET /plain/:name .*http.route=/plain/:name network.protocol.version=1.1 url.path=/plain/ada '
    check "server: one over HTTP/2 says so" has "$got" '^SPAN GET /plain/:name .*http.route=/plain/:name network.protocol.version=2 url.path=/plain/two '
    check "server: a panic is a failure" has "$got" '^SPAN GET /boom .*status=2 message=500 .*\| error.type=500 .*http.response.status_code=500 '
    check "server: what matches nothing has no route" has "$got" '^SPAN GET \| .*http.request.method=GET http.response.status_code=404 network.protocol.version=1.1 url.path=/nope/1 '
    check "server: a method that's not there" has "$got" '^SPAN DELETE \| .*http.response.status_code=405 '
    check "server: a method that isn't one can't name anything" has "$got" '^SPAN _OTHER \| .*http.request.method=_OTHER http.response.status_code=405 '
    check "server: a parent's traceparent counts" has "$got" '^SPAN GET /plain/:name .*trace=0af7651916cd43dd8448eb211c80319c span=[0-9a-f]{16} parent=b7ad6b7169203331 .*url.path=/plain/parented'
    check "server: one that isn't sampled isn't sent" has_not "$got" '1af7651916cd43dd8448eb211c80319c.*(SPAN|url.path=/plain/unsampled)'
    check "server: and its span isn't either" has_not "$got" 'url.path=/plain/unsampled'
    check "server: one that can't be read is a new trace" has "$got" '^SPAN GET /plain/:name .* parent= .*url.path=/plain/unreadable'
    check "server: a metric, by what matched" has "$got" '^METRIC http.server.request.duration \| histogram temporality=2 monotonic=false unit=s value=count=[0-9]+ .* \| http.request.method=GET http.response.status_code=200 http.route=/users/:id network.protocol.version=1.1 url.scheme=http \|'
    check "server: a failure on it says what kind" has "$got" '^METRIC http.server.request.duration \| .* \| error.type=500 http.request.method=GET http.response.status_code=500 http.route=/boom network.protocol.version=1.1 url.scheme=http \|'
    check "server: never by what was asked" has_not "$got" '^METRIC .*(users/7|/nope|plain/ada)'
    check "server: what matches nothing, and it has a metric" has "$got" '^METRIC http.server.request.duration \| .* \| http.request.method=GET http.response.status_code=404 network.protocol.version=1.1 url.scheme=http \|'
    check "server: a request id in a log record" has "$got" '^LOG in a handler .*requestId=abc-123 '
    check "server: an access log, with it" has "$got" '^LOG GET /open 200 in [0-9.]+ ms \| logger=http.access severity=9 .*requestId=abc-123 '
    check "server: which is in the request's trace" has "$got" "^LOG GET /users/7 200 in [0-9.]+ ms \| .*trace=$(sed -nE '/^SPAN GET \/users\/:id .*url.path=\/users\/7 .*status_code=200/{s/.* trace=([^ ]*).*/\1/p;q}' "$got")"
    check "server: one that can't be logged is left out" has_not "$got" 'requestId=no'
    check "server: and goes to the console too" has "$work/out" 'INFO  http.access: GET /open 200 in .* requestId=abc-123'
    upstream=$(of "$got" 'SPAN GET /upstream' span)
    is "server: a request out is under what made it" "$upstream" "$(sed -nE '/^SPAN GET \| .*kind=3 /{s/.* parent=([^ ]*).*/\1/p;q}' "$got")"
    made=$(sed -nE '/^SPAN GET \| .*kind=3 /{s/.* span=([^ ]*).*/\1/p;q}' "$got")
    check "server: and what that reached is under that" has "$got" "^SPAN GET /open .*parent=$made "
    check "server: it says what it asked" has "$got" '^SPAN GET \| .*kind=3 .*http.request.method=GET http.response.status_code=200 network.protocol.version=1.1 server.address=127.0.0.1 server.port=[0-9]+ url.full=http://127.0.0.1:[0-9]+/open'
    check "server: a metric for that, by which server" has "$got" '^METRIC http.client.request.duration \| histogram .* \| http.request.method=GET http.response.status_code=200 server.address=127.0.0.1 server.port=[0-9]+ \|'
    check "server: a request that failed says why" has "$got" '^SPAN GET \| .*kind=3 status=2 message=.* \| error.type=connection_refused http.request.method=GET server.address=127.0.0.1 server.port=1 url.full=http://127.0.0.1:1/here\?\*\*\* \|'
    check "server: and is counted by that" has "$got" '^METRIC http.client.request.duration \| .* \| error.type=connection_refused http.request.method=GET server.address=127.0.0.1 server.port=1 \|'
    check "server: with no status to speak of" has_not "$got" 'http.response.status_code=-1'
    made=$(sed -nE '/^SPAN POST \| .*kind=3 /{s/.* span=([^ ]*).*/\1/p;q}' "$got")
    check "server: a body made in pieces has one client span, with what came back" has "$got" "^SPAN POST \| .*span=$made parent=$(of "$got" 'SPAN GET /pieces-out' span) kind=3 .*http.request.method=POST http.response.status_code=201 "
    check "server: and what it reached is under that" has "$got" "^SPAN POST /orders.*parent=$made "
    made=$(sed -nE '/^SPAN GET \| .*http.response.status_code=101 /{s/.* span=([^ ]*).*/\1/p;q}' "$got")
    check "server: a WebSocket's handshake has a client span" test -n "$made"
    check "server: and what it reached is under that" has "$got" "^SPAN GET /socket .*parent=$made .*http.response.status_code=101 "
    check "server: and is under what opened it" has "$got" "^SPAN GET \| .*span=$made parent=$(of "$got" 'SPAN GET /socket-out' span) "
    check "server: a WebSocket is never what its route gives back" has_not "$got" 'http.response.status_code=426'
    check "server: what's turned away too soon for a handler is counted" has "$got" '^METRIC sloppy.http.server.refused \| sum .*value=1 \| http.response.status_code=431 \|'
    check "server: by what it was" has "$got" '^METRIC sloppy.http.server.refused \| sum .*value=1 \| http.response.status_code=400 \|'
    check "server: sending isn't a span" has_not "$got" 'url.full=.*/v1/'

    # Several processes: each with a name and its own numbers, which are all there at the end, and what came before they started isn't counted again.
    collecting ok "workers_$flavour"
    : >"$work/out" # before it starts, or what a server before it said is read as this one's
    OTEL_EXPORTER_OTLP_ENDPOINT=$endpoint "$app" workers 3 >"$work/out" 2>"$work/err" &
    pid=$!
    within 30 has "$work/out" '^port ' || fail "the server didn't start"
    base=http://127.0.0.1:$(sed -n 's/^port //p' "$work/out")
    sent=0
    for _ in $(seq 1 30); do
        [ "$(ask "$base/plain/worker")" = 200 ] && sent=$((sent + 1))
    done
    is "workers: they all got answers" 30 "$sent"
    # Long enough for what a worker sends to be followed by more, as a span made by sending would be in that.
    check "workers: they send as they go" within 20 has "$got" '^SPAN GET /plain/:name '
    sleep 1.5
    kill -TERM "$pid"
    wait "$pid"
    is "workers: they stop as usual" 0 "$?"
    check "workers: no reports" no_reports "$work/err"
    done_collecting
    is "workers: nothing's lost at the end" 30 "$(count "$got" '^SPAN GET /plain/:name ')"
    instances=$(sed -nE '/^METRIC http.server.request.duration /{s/.*service.instance.id=([0-9a-f]+).*/\1/p}' "$got" | sort -u | wc -l)
    is "workers: they're one program, so it says one thing" 1 "$instances"
    total=$(sed -nE '/^METRIC http.server.request.duration /{s/.*value=count=([0-9]+).*service.instance.id=([0-9a-f]+).*/\2 \1/p}' "$got" | awk '{ last[$1] = $2 } END { for (who in last) sum += last[who]; print sum }')
    is "workers: what they counted adds up" 30 "$total"
    is "workers: what's from before they started is only there once" 1 "$(sed -nE '/^METRIC server.boots /{s/.*service.instance.id=([0-9a-f]+).*/\1/p}' "$got" | sort -u | wc -l)"
    check "workers: sending isn't a span" has_not "$got" 'url.full=.*/v1/'

    # A worker as it's meant to run, in tasks of its own, with what they inherit.
    collecting ok "worker_$flavour"
    rm -f "$work/jobs.db"*
    : >"$work/out" # before it starts, or what a server before it said is read as this one's
    OTEL_EXPORTER_OTLP_ENDPOINT=$endpoint "$app" worker "$work/jobs.db" >"$work/out" 2>"$work/err" &
    pid=$!
    five_jobs() { [ "$(count "$got" '^SPAN ship process .*status=0 ')" -eq 5 ]; }
    check "a running worker: its jobs are spans, as it goes" within 30 five_jobs
    check "a running worker: and it hasn't finished" kill -0 "$pid"
    kill -TERM "$pid"
    wait "$pid"
    is "a running worker: it stops as usual" 0 "$?"
    done_collecting
    check "a running worker: its log records say which job" has "$got" '^LOG shipping 3 \| .*jobId=[0-9]+ jobKind=ship '
    check "a running worker: no reports" no_reports "$work/err"

    # Jobs, with what asked for them, and what happens to them.
    collecting ok "jobs_$flavour"
    rm -f "$work/jobs.db"*
    OTEL_EXPORTER_OTLP_ENDPOINT=$endpoint "$app" jobs "$work/jobs.db" >"$work/out" 2>"$work/err"
    is "jobs: it exits as usual" 0 "$?"
    done_collecting
    asked=$(sed -n 's/^asked by 00-\([0-9a-f]*\)-\([0-9a-f]*\)-01$/\1:\2/p' "$work/out")
    sent=$(sed -nE "/^SPAN ship send .*parent=${asked#*:} /{s/.* trace=([^ ]*) span=([^ ]*) .*/\1:\2/p;q}" "$got")
    check "jobs: going in a queue is a span, under what asked" has "$got" "^SPAN ship send .*trace=${asked%:*} span=${sent#*:} parent=${asked#*:} kind=4 status=0 message= links= \| messaging.destination.name=ship messaging.operation.name=send messaging.system=sloppy.queue \|"
    check "jobs: a payload carries that" has "$work/out" "^payload \{\"__traceparent\":\"00-${sent%:*}-${sent#*:}-01\",\"id\":1,\"site\":\"oslo\"\}$"
    check "jobs: a job is a span, linked to that" has "$got" "^SPAN ship process .*kind=5 status=0 message= links=$sent \| messaging.destination.name=ship messaging.message.id=1 messaging.operation.name=process messaging.system=sloppy.queue sloppy.queue.attempt=0 \|"
    check "jobs: how many went in" has "$got" '^METRIC messaging.client.sent.messages \| sum temporality=2 monotonic=true unit=\{message\} value=[0-9]+ \| messaging.destination.name=ship messaging.operation.name=send messaging.system=sloppy.queue \|'
    check "jobs: what's in a job's own span is under it" has "$got" "^SPAN INSERT queue_job .*parent=${sent#*:} "
    check "jobs: its own trace" has_not "$got" "^SPAN ship process .*trace=${asked%:*}"
    check "jobs: a handler's error is a failure" has "$got" '^SPAN ship process .*status=2 message=no such site .*messaging.message.id=2 '
    check "jobs: a panic is a failure" has "$got" '^SPAN ship process .*status=2 message=it panicked, or it was cancelled .*messaging.message.id=3 '
    check "jobs: a log record knows which job" has "$got" '^LOG shipping 1 \| .*jobId=1 jobKind=ship .*\|'
    is "jobs: and the span" "$(sed -nE '/^SPAN ship process .*messaging.message.id=1 /{s/.* span=([^ ]*) .*/\1/p;q}' "$got")" "$(sed -nE '/^LOG shipping 1 /{s/.* span=([^ ]*) .*/\1/p;q}' "$got")"
    check "jobs: one that's dead is logged" has "$got" '^LOG job 2 of ship is dead after 1 failures: no such site \| logger=queue severity=13'
    check "jobs: one that's panicked and dead too" has "$got" '^LOG job 3 of ship is dead after 1 failures'
    check "jobs: one that's recovered" has "$got" '^LOG job 4 of ship was recovered, as its worker stopped answering \| logger=queue severity=13'
    check "jobs: one that's fenced" has "$got" '^LOG job 4 of ship was fenced: .* \| logger=queue severity=13'
    check "jobs: how long they took, with how many went well" has "$got" '^METRIC messaging.process.duration \| histogram temporality=2 monotonic=false unit=s value=count=101 .*\| messaging.destination.name=ship messaging.operation.name=process messaging.system=sloppy.queue sloppy.queue.outcome=ok \|'
    check "jobs: an error and a panic are both failures" has "$got" '^METRIC messaging.process.duration \| .*value=count=2 .*sloppy.queue.outcome=failed \|'
    check "jobs: one that lost its lease is fenced" has "$got" '^METRIC messaging.process.duration \| .*value=count=1 .*sloppy.queue.outcome=fenced \|'
    check "jobs: the dead are counted, however they died" has "$got" '^METRIC sloppy.queue.jobs.dead \| sum temporality=2 monotonic=true unit=\{job\} value=3 \| messaging.destination.name=ship messaging.operation.name=process messaging.system=sloppy.queue \|'
    check "jobs: how many are due, and only those" has "$got" '^METRIC sloppy.queue.jobs.waiting \| gauge .*unit=\{job\} value=2.0 \| messaging.system=sloppy.queue sloppy.queue.name=backlog \|'
    check "jobs: how long the first has waited" has "$got" '^METRIC sloppy.queue.jobs.oldest \| gauge .*unit=s value=60.0 \| messaging.system=sloppy.queue sloppy.queue.name=backlog \|'
    check "jobs: a queue that's emptied says so" has "$got" '^METRIC sloppy.queue.jobs.waiting \| gauge .*value=0.0 \| messaging.system=sloppy.queue sloppy.queue.name=emptied \|'
    check "jobs: and nothing has waited" has "$got" '^METRIC sloppy.queue.jobs.oldest \| gauge .*value=0.0 \| messaging.system=sloppy.queue sloppy.queue.name=emptied \|'
    is "jobs: and it knows" "then Fenced" "$(grep '^then' "$work/out")"
    check "jobs: on the console too" has "$work/out" 'WARN  queue: job 2 of ship is dead'
    is "jobs: a worker with plenty to do still lets them go, and loses none" 0 "$(stat_of "$work/out" dropped)"

    # Notes, which are a library of their own with no instruments in `otel` itself.
    build/sloppy build "$how" -o "$work/notes_$flavour" tests/otel/notes.slop || exit 1
    collecting ok "notes_$flavour"
    OTEL_EXPORTER_OTLP_ENDPOINT=$endpoint "$work/notes_$flavour" >"$work/out" 2>"$work/err"
    is "notes: it exits as usual" 0 "$?"
    done_collecting
    asked=$(sed -n 's/^asked by 00-\([0-9a-f]*\)-\([0-9a-f]*\)-01$/\1:\2/p' "$work/out")
    is "notes: the slow one was told once" "missed 1" "$(grep '^missed' "$work/out")"
    is "notes: publishing is a span each time, under what asked" 5 "$(count "$got" "^SPAN changed send .*trace=${asked%:*} .*parent=${asked#*:} kind=4 status=0 .*messaging.destination.name=changed messaging.operation.name=send messaging.system=sloppy.notify ")"
    check "notes: what subscriptions were given, 5 to one and 2 to the other" has "$got" '^METRIC sloppy.notify.notes \| sum temporality=2 monotonic=true unit=\{note\} value=7 \| messaging.destination.name=changed sloppy.notify.outcome=heard \|'
    check "notes: and what one was told it missed" has "$got" '^METRIC sloppy.notify.notes \| sum .*value=1 \| messaging.destination.name=changed sloppy.notify.outcome=behind \|'
    check "notes: falling behind is logged" has "$got" '^LOG a subscription to changed fell behind, and was told it missed notes \| logger=notify severity=13'
    check "notes: no reports" no_reports "$work/err"
done

# Statements, on SQLite. tests/sql/otel_queries.slop is PostgreSQL and `dynamicsql`.
flavour=queries
# A debug build's C is cut into files, and its pool has to be one pool to all of them: what a header kept `static` was a pool to a file,
# and nothing let go of what another file's code had kept. The leak check is what says so.
build/sloppy build -o "$work/app_cut" tests/otel/app.slop || exit 1
rm -f "$work/queries.db"*
(unset OTEL_EXPORTER_OTLP_ENDPOINT; "$work/app_cut" queries "$work/queries.db" >/dev/null 2>"$work/err")
is "a build cut into files has one pool, and lets go of it" 0 "$?"
rm -f "$work/queries.db"*
collecting ok "queries"
OTEL_EXPORTER_OTLP_ENDPOINT=$endpoint "$app" queries "$work/queries.db" >"$work/out" 2>"$work/err"
is "it exits as usual" 0 "$?"
done_collecting
asking=$(of "$got" 'SPAN asking' span)
check "a statement is a span, under what it's in" has "$got" "^SPAN INSERT notes .*parent=$asking kind=3 status=0 .*\| db.collection.name=notes db.operation.name=INSERT db.query.text=insert into notes \(name\) values \(\?1\) db.system.name=sqlite \|"
check "with no values in what's sent" has_not "$got" 'db.query.text=.*first'
check "one that fails says so, and how" has "$got" '^SPAN INSERT notes .*status=2 message=[0-9]+ .*\| db.collection.name=notes .*error.type=[0-9]+ '
check "a query" has "$got" '^SPAN SELECT notes .*db.operation.name=SELECT'
check "a transaction's commit" has "$got" "^SPAN COMMIT .*parent=$asking kind=3 status=0 .*db.operation.name=COMMIT db.system.name=sqlite"
check "an update" has "$got" '^SPAN UPDATE notes '
check "and what's in a pool's" has "$got" '^SPAN DELETE notes '
check "what's in nothing has no span" has_not "$got" 'db.query.text=.*count'
check "and is counted" has "$got" '^METRIC db.client.operation.duration \| histogram .*value=count=3 .*\| db.collection.name=notes db.operation.name=SELECT db.system.name=sqlite \|'
check "by how it failed" has "$got" '^METRIC db.client.operation.duration \| .*value=count=1 .*\| db.collection.name=notes db.operation.name=INSERT db.system.name=sqlite error.type=[0-9]+ \|'
check "how long a pool took" has "$got" '^METRIC db.client.connection.wait_time \| histogram .*value=count=1 .*\| db.client.connection.pool.name=[0-9]+ \|'
check "how many it has" has "$got" '^METRIC db.client.connection.count \| gauge .*value=1.0 \| db.client.connection.pool.name=[0-9]+ \|'
check "and how many gave up" has "$got" '^METRIC db.client.connection.timeouts \| sum .*value=1 \| db.client.connection.pool.name=[0-9]+ \|'
is "nothing was lost" 0 "$(stat_of "$work/out" dropped)"

# A program that doesn't import `otel` has none of this in it, and one that does has it.
flavour=cost
carried build/sloppy tests/otel/sql_plain.slop "$work/plain.carries"
check "a program with SQL and no \`otel\` has SQLite in it" has "$work/plain.carries" 'sl_sqlite_run'
check "and none of it is about this" has_not "$work/plain.carries" 'dbQuery|queryEnd|db\.client\.'
carried build/sloppy tests/otel/app.slop "$work/traced.carries"
check "one that does has it" has "$work/traced.carries" 'db\.client\.operation\.duration'

# TLS is up to a program, as a certificate's something only it can know, and one that doesn't ask has none of it.
flavour=tls
build/sloppy build --release -o "$work/plain" tests/otel/plain.slop || exit 1
check "no \`tls:\` means no OpenSSL" bash -c "! ldd '$work/plain' | grep -q libssl"
OTEL_EXPORTER_OTLP_ENDPOINT=https://127.0.0.1:1 "$work/plain" >"$work/out" 2>"$work/err"
is "no \`tls:\`: it exits as usual" 0 "$?"
check "no \`tls:\`: that's what it says of https" has "$work/err" '^otel: TLS with 127.0.0.1 failed: .*tls'
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout "$work/key.pem" -out "$work/cert.pem" -days 2 -subj /CN=localhost -addext subjectAltName=DNS:localhost 2>/dev/null || exit 1
TLS_CERT=$work/cert.pem TLS_KEY=$work/key.pem collecting ok tls
OTEL_EXPORTER_OTLP_ENDPOINT=https://localhost:${endpoint##*:} "$app" tls "$work/cert.pem" >"$work/out" 2>"$work/err"
is "with \`tls:\`: it exits as usual" 0 "$?"
done_collecting
check "with \`tls:\`: it went" has "$got" '^SPAN over TLS '
is "with \`tls:\`: and it knows" 1 "$(stat_of "$work/out" exported)"
check "with \`tls:\`: no reports" no_reports "$work/err"
collecting ok tls_server
: >"$work/out" # before it starts, or what a server before it said is read as this one's
OTEL_EXPORTER_OTLP_ENDPOINT=$endpoint "$app" tls-server "$work/cert.pem" "$work/key.pem" >"$work/out" 2>"$work/err" &
pid=$!
within 30 has "$work/out" '^port ' || fail "the server didn't start"
is "a server with TLS: it answers" 200 "$(curl -sS --noproxy '*' --max-time 20 -k -o /dev/null -w '%{http_code}' "https://127.0.0.1:$(sed -n 's/^port //p' "$work/out")/secure")"
check "a server with TLS: it says so" within 20 has "$got" '^SPAN GET /secure .*url.scheme=https '
kill -TERM "$pid"
wait "$pid"
done_collecting

# Restarting on a change: what's been asked of the old one is sent as it goes, and the new one is another process.
flavour=watch
project=$work/watched
mkdir -p "$project"
cp tests/otel/watched.slop "$project/main.slop"
collecting ok watch
OTEL_EXPORTER_OTLP_ENDPOINT=$endpoint build/sloppy run --watch "$project/main.slop" >"$work/watch-out" 2>"$work/watch-err" &
watcher=$!
check "it starts" within 120 has "$work/watch-out" '^port '
base=http://127.0.0.1:$(sed -n 's/^port //p' "$work/watch-out" | head -1)
is "the first run" "first run" "$(curl -sS --noproxy '*' --max-time 20 "$base/which")"
sed -i 's/first run/second run/' "$project/main.slop"
said_second() { [ "$(curl -sS --noproxy '*' --max-time 20 "$base/which" 2>/dev/null)" = "second run" ]; }
check "the next run" within 120 said_second
kill -TERM "$watcher"
wait "$watcher" 2>/dev/null
done_collecting
check "what the first run was asked went" has "$got" '^SPAN GET /which '
is "and each is its own" 2 "$(sed -nE '/^SPAN GET \/which /{s/.*service.instance.id=([0-9a-f]+).*/\1/p}' "$got" | sort -u | wc -l)"

# The example, in the same way, as it's what someone will try first.
flavour=example
build/sloppy build --release -o "$work/example" ../examples/otel/main.slop || exit 1
collecting ok example
: >"$work/out" # before it starts, or what a server before it said is read as this one's
PORT=0 OTEL_EXPORTER_OTLP_ENDPOINT=$endpoint "$work/example" >"$work/out" 2>"$work/err" &
pid=$!
check "it starts" within 20 has "$work/out" 'listening on [0-9]+'
is "it answers" "hello there" "$(curl -sS --noproxy '*' --max-time 20 "http://127.0.0.1:$(sed -nE 's/.*listening on ([0-9]+).*/\1/p' "$work/out")/hello/there")"
kill -TERM "$pid"
wait "$pid"
is "it stops as usual" 0 "$?"
done_collecting
check "its request" has "$got" '^SPAN GET /hello/:name '
check "its span" has "$got" '^SPAN choosing the words '
check "its counter" has "$got" '^METRIC hello.greeted \| .*value=1 '
check "its log" has "$got" '^LOG saying hello to there \| logger=hello '
check "what comes before \`run\` goes too" has "$got" '^LOG listening on '

if [ "$failures" -gt 0 ]; then
    echo "$failures failed"
    exit 1
fi
echo "ok tests/otel"
