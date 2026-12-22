#!/usr/bin/env bash
# `import std/cache`: the tests in tests/cache/cache.slop, with a clock and other tasks, and in cores.slop, from eight cores at once, under ASan and UBSan with leak
# checking and then with --release, whose free lists ASan bypasses, with the language's own leak check. Then a server with four workers and one cache, asked by
# curl, and what a load sends to a collector in a program that imports `otel`.
#
#   tests/cache/test.sh --rounds 100    runs the tests from other cores that many times in each build, where once is the usual
#   SLOPPY_CACHE_FLAVOURS=--release     only that build, for a mutation run
set -u
guard_seconds=900
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
work=$PWD/build/cache
rm -rf "$work"
mkdir -p "$work"
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$PWD/build/xdg}
export SLOPPY_CHECK_LEAKS=1
rounds=1
[ "${1:-}" = "--rounds" ] && rounds=${2:-1}

test_area="cache"
no_reports() { ! grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked ' "$1"; }

says_what_it_should() { # a flavour: tests/run/cache.slop prints what its `// expect:` lines say, as the compiler's own tests check too
    timeout -k 5 120 build/sloppy run "$1" tests/run/cache.slop >"$work/said" 2>"$work/said.err" || return 1
    sed -n 's,^// expect: ,,p' tests/run/cache.slop | diff - "$work/said" >"$work/said.diff" && no_reports "$work/said.err"
}

for flavour in ${SLOPPY_CACHE_FLAVOURS:---sanitize --release}; do
    check "$flavour: eviction order, weights and counts as known answers" says_what_it_should "$flavour"
    [ -s "$work/said.diff" ] && sed 's/^/  | /' "$work/said.diff" | head -20
    for file in cache.slop cores.slop; do
        times=1
        [ "$file" = cores.slop ] && times=$rounds
        for round in $(seq 1 "$times"); do
            timeout -k 5 300 build/sloppy test "$flavour" "tests/cache/$file" >"$work/out" 2>&1
            code=$?
            if [ "$code" -eq 0 ] && grep -q ', 0 failed' "$work/out" && no_reports "$work/out"; then
                pass "$flavour $file: $(tail -1 "$work/out")"
            else
                fail "$flavour $file: exit code $code"
                grep -v '^ok ' "$work/out" | cut -c1-400 | sed 's/^/  | /' | tail -40
                cp "$work/out" "$work/failed-$file$flavour-$round.out"
            fi
        done
    done
done
# Under ThreadSanitizer, which needs glibc, so a musl build has nothing to run this with. tests/cache/races.slop cancels nothing, as it can't follow that.
if [ -z "${SLOPPY_CACHE_FLAVOURS:-}" ]; then
    if build/sloppy build --tsan -o "$work/races" tests/cache/races.slop 2>"$work/build.err"; then
        TSAN_OPTIONS="halt_on_error=0 exitcode=66" timeout -k 5 300 "$work/races" >"$work/tsan.out" 2>"$work/tsan.err"
        code=$?
        if [ "$code" -ne 66 ] && ! grep -q "ThreadSanitizer:" "$work/tsan.err"; then
            pass "no races from eight cores, as ThreadSanitizer sees them"
        else
            fail "ThreadSanitizer: exit code $code"
            head -30 "$work/tsan.err"
        fi
        is "and it did the work" "$(sed -n 's,^// expect: ,,p' tests/cache/races.slop)" "$(cat "$work/tsan.out")"
    else
        echo "SKIPPED ThreadSanitizer isn't available here: $(head -1 "$work/build.err")"
    fi
fi

carried build/sloppy tests/image/plain.slop "$work/plain.carries"
check "a program that doesn't import it has none of it" [ -s "$work/plain.carries" ] && check "not even a name" sh -c "! grep -qi 'cache' '$work/plain.carries'"
carried build/sloppy tests/run/cache.slop "$work/used.carries"
check "and one that does has no telemetry in it" sh -c "[ -s '$work/used.carries' ] && ! grep -qi 'otel' '$work/used.carries'"

# One cache behind four workers, from outside.
server=$work/server
build/sloppy build --sanitize -o "$server" tests/cache/server.slop || exit 1
"$server" >"$work/server-out" 2>"$work/server-err" &
pid=$!
collector=
clean_up() {
    kill -KILL "$pid" $collector 2>/dev/null
    wait 2>/dev/null
}
trap clean_up EXIT
port=
for _ in $(seq 1 1500); do
    port=$(sed -n 's/^port //p' "$work/server-out")
    [ -n "$port" ] && break
    sleep 0.01
done
if [ -z "$port" ]; then
    fail "the server didn't start"
    cat "$work/server-err"
    exit 1
fi
url="http://127.0.0.1:$port"
asked() { curl -sS --max-time 30 "$url/asked"; }
stat() { curl -sS --max-time 30 "$url/stats" | sed -n "s/.*\"$1\":\([0-9]*\).*/\1/p"; }

for n in $(seq 1 40); do
    curl -sS --max-time 30 -o "$work/user-$n" "$url/users/7" &
    asking="${asking:-} $!"
done
wait $asking
is "forty requests at once for one user get the same answer" "40 {\"id\":7,\"name\":\"user 7\"}" "$(for file in "$work"/user-*; do cat "$file" && echo; done | sort | uniq -c | sed 's/^ *//')"
is "from one load, whichever workers they reached" 1 "$(asked)"
# One that came after the load was over is a hit, which a busy machine can bring about.
is "each counted once" "40 1" "$(($(stat hits) + $(stat misses))) $(stat loads)"
hits=$(stat hits)
is "and the next is a hit" '{"id":7,"name":"user 7"}' "$(curl -sS --max-time 30 "$url/users/7")"
is "which loads nothing" "1 $((hits + 1))" "$(asked) $(stat hits)"
is "a load that fails is the handler's error" 404 "$(curl -sS --max-time 30 -o "$work/body" -w '%{http_code}' "$url/users/-3")"
is "and isn't kept" "2 1 1" "$(asked) $(stat loadFailures) $(stat size)"
is "taken out, by any worker" '"user 7"' "$(curl -sS --max-time 30 -X DELETE "$url/users/7")"
is "it's gone for all of them" "0000" "$(for _ in 1 2 3 4; do stat size; done | tr -d '\n')"

kill -TERM "$pid"
wait "$pid"
is "the server stops as usual" 0 $?
check "and the sanitizers had nothing to say about it" no_reports "$work/server-err"
no_reports "$work/server-err" || sed 's/^/  | /' "$work/server-err" | tail -30

# With `import std/otel`, against the collector tests/otel has.
build/sloppy build --release -o "$work/collector" tests/otel/collector.slop || exit 1
build/sloppy build --sanitize -o "$work/traced" tests/cache/traced.slop || exit 1
MODE=ok "$work/collector" >"$work/got" 2>"$work/got.err" &
collector=$!
for _ in $(seq 1 1500); do
    grep -q '^port ' "$work/got" && break
    sleep 0.01
done
OTEL_EXPORTER_OTLP_ENDPOINT=http://127.0.0.1:$(sed -n 's/^port //p' "$work/got") timeout -k 5 60 "$work/traced" >"$work/out" 2>"$work/err"
is "with otel: it runs as it would" 0 $?
is "with otel: and loads what it would" "1|250 250 0|" "$(head -2 "$work/out" | tr '\n' '|')"
check "with otel: no reports" no_reports "$work/err"
kill -TERM "$collector"
wait "$collector"
collector=
asking_span=$(sed -n 's/^SPAN asking | .* span=\([0-9a-f]*\) .*/\1/p' "$work/got")
check "with otel: the span that asked is there" [ -n "$asking_span" ]
is "with otel: a load is a span under the one that asked, and a hit or a load outside \`run\` is none" 2 "$(grep -c "^SPAN cache.load prices | .* parent=$asking_span " "$work/got")"
is "with otel: and they're the only ones" 2 "$(grep -c '^SPAN cache.load' "$work/got")"
check "with otel: one that failed says so" grep -q '^SPAN cache.load prices | .* status=2 message=Down { why: "the price list is down" }' "$work/got"
check "with otel: and one that worked doesn't" grep -q '^SPAN cache.load prices | .* status=0 message= ' "$work/got"
check "with otel: what was sent is all as it should be" sh -c "! grep -q '^BAD' '$work/got'"

if [ "$failures" -gt 0 ]; then
    echo "FAILED tests/cache: $failures"
    exit 1
fi
echo "ok tests/cache"
