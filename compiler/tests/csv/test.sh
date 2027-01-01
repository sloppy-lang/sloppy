#!/usr/bin/env bash
# `import std/csv`: the tests in tests/csv/csv.slop under ASan and UBSan with leak checking, and then with --release, whose free lists ASan bypasses, and `.csv` on an HTTP server, with curl.
#
#   tests/csv/test.sh --speed    also times reading 100 MB of ordinary rows, and says how fast that was. It checks nothing, as the answer depends on what else is running.
set -u
guard_seconds=600
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
work=$PWD/build/csv
rm -rf "$work"
mkdir -p "$work"
export SLOPPY_CHECK_LEAKS=1

test_area="csv"

for flavour in --sanitize --release; do
    build/sloppy test "$flavour" tests/csv/csv.slop >"$work/out" 2>&1
    code=$?
    if [ "$code" -eq 0 ] && grep -q ', 0 failed' "$work/out" && ! grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked ' "$work/out"; then
        pass "$flavour: $(tail -1 "$work/out")"
    else
        fail "$flavour: exit code $code"
        grep -v '^ok ' "$work/out" | sed 's/^/  | /' | tail -40
    fi
done

# A record eight times as long comes in eight times the pieces, and takes as long as eight of the shorter ones. Read again from its start for each piece, it would take eight
# times that. It's the CPU's time that's compared, as how long something takes depends on what else the machine is doing.
cpu() { # how many milliseconds of it a command takes
    local TIMEFORMAT='%3U %3S' user system
    read -r user system < <({ time "$@" >/dev/null; } 2>&1)
    echo $((10#${user/./} + 10#${system/./}))
}
build/sloppy build --release -o "$work/pieces" tests/csv/pieces.slop || exit 1
long=$(cpu "$work/pieces" 4 4194304) short=$(cpu "$work/pieces" 32 524288)
check "a record in many pieces is read once: $long ms, and $short ms for shorter ones" [ "$long" -lt $((short * 3)) ]

# A type that can't be a row stops the build at the program's call, in the library's own words.
build/sloppy check tests/csv/bad_types.slop >"$work/bad" 2>&1
is "a program with types that can't be rows doesn't build" 1 $?
said() { check "$1" grep -qF "$2" "$work/bad"; }
said "a field that's a list" 'tests/csv/bad_types.slop:10:9: error: `Tagged.tags` can'"'"'t be a cell, which holds a number, a `bool`, text, a union of names, or a type of one of those'
said "a tuple" 'tests/csv/bad_types.slop:11:15: error: a row is read into a record and written from one, which this isn'"'"'t'
said "a list, to a decoder" 'tests/csv/bad_types.slop:12:15: error: a row is read into a record and written from one, which this isn'"'"'t'
said "a union, to an encoder" 'tests/csv/bad_types.slop:13:15: error: a row is read into a record and written from one, which this isn'"'"'t'
is "and that's all it says" "4 errors" "$(tail -1 "$work/bad")"

carried build/sloppy tests/image/plain.slop "$work/plain.carries"
check "a program that doesn't import it has none of it" [ -s "$work/plain.carries" ] && check "not even a name" sh -c "! grep -qi 'csv' '$work/plain.carries'"

# `.csv` from outside, with curl: an export going out as it's made.
server=$work/server
build/sloppy build --sanitize -o "$server" tests/csv/server.slop || exit 1
"$server" >"$work/server-out" 2>"$work/server-err" &
pid=$!
clean_up() {
    kill -KILL "$pid" 2>/dev/null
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
header() { tr -d '\r' <"$work/head" | sed -n "s/^$1: //Ip" | head -1; }
fetched() { # what to ask for, then curl's arguments. Leaves the body and headers in $work
    local path=$1
    shift
    curl -sS --max-time 30 -D "$work/head" -o "$work/body" "$@" "$url$path"
}
same() { # what it shows, then what the body should be, as `printf` takes it
    printf "$2" >"$work/wanted"
    check "$1" cmp -s "$work/wanted" "$work/body"
}

fetched '/orders?n=3'
same "a header, and a line for each" 'orderId,customer,note\n1,=Ada,\n2,"Hopper, Grace",\n3,=Ada,"said ""hi"""\n'
is "and it says what it is" "text/csv; charset=utf-8" "$(header content-type)"
fetched '/orders?n=0'
same "nothing to send is still a header" 'orderId,customer,note\n'
fetched '/sheet?n=2'
same "with what a spreadsheet wants" 'Order ID;customer;note\r\n1;'"'"'=Ada;\r\n2;Hopper, Grace;\r\n'
fetched '/v1/orders?n=1'
same "in a group" 'orderId,customer,note\n1,=Ada,\n'
fetched '/orders?n=200000'
is "a big one is all there" 200001 "$(wc -l <"$work/body")"
is "and goes in chunks" chunked "$(header transfer-encoding)"
fetched '/orders?n=200000' -H 'Accept-Encoding: gzip'
is "gzip when it's asked for" gzip "$(header content-encoding)"
is "and a gzip program can read it" 200001 "$(gzip -dc "$work/body" | wc -l)"
code=$(curl -sS --max-time 30 -o "$work/body" -w '%{http_code}' "$url/refused")
is "failing early is a refusal" 409 "$code"
fetched '/json?n=1'
same "and a JSON array is what it was" '[{"orderId":1,"customer":"=Ada","note":null}]'

kill -TERM "$pid"
wait "$pid"
if grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked ' "$work/server-err"; then
    fail "a sanitizer had something to say about the server"
    sed 's/^/  | /' "$work/server-err" | tail -30
else
    pass "the sanitizers had nothing to say about the server"
fi

if [ "${1:-}" = "--speed" ]; then
    build/sloppy build --release -o "$work/speed" tests/csv/speed.slop || exit 1
    "$work/speed" make "$work/rows.csv" 100 || exit 1
    megabytes=$(($(wc -c <"$work/rows.csv") / 1000000))
    timed() { # what to call it, then a command
        local what=$1 started ms
        shift
        started=$(date +%s%N)
        "$@" >"$work/said" || fail "$what"
        ms=$((($(date +%s%N) - started) / 1000000))
        echo "$what: $megabytes MB in $ms ms, which is $((megabytes * 1000 / (ms + 1))) MB/s, and it said: $(cat "$work/said")"
    }
    echo "load average: $(cut -d' ' -f1-3 /proc/loadavg)"
    timed "wc -l" wc -l "$work/rows.csv"
    timed "rows, a piece at a time" "$work/speed" rows "$work/rows.csv"
    timed "a type, a piece at a time" "$work/speed" typed "$work/rows.csv"
    rm -f "$work/rows.csv"
fi

if [ "$failures" -gt 0 ]; then
    echo "FAILED tests/csv: $failures"
    exit 1
fi
echo "ok tests/csv"
