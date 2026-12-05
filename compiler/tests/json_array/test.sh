#!/usr/bin/env bash
# `.jsonArray` from outside, with curl: rows from a query going out as one array, what a client's `Accept-Encoding` gets it, and how it ends when things go right and wrong. It runs under ASan and
# UBSan with leak checking, and any report from them fails it.
set -u
guard_seconds=120
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
work=$PWD/build/json_array
rm -rf "$work"
mkdir -p "$work"
server=$work/server
build/sloppy build --sanitize -o "$server" tests/json_array/server.slop || exit 1
export SLOPPY_CHECK_LEAKS=1

test_area="json_array"
. tests/lib.sh

"$server" "$work/items.db" >"$work/out" 2>"$work/err" &
pid=$!
clean_up() {
    kill -KILL "$pid" 2>/dev/null
    wait 2>/dev/null
}
trap clean_up EXIT
port=
for _ in $(seq 1 1500); do
    port=$(sed -n 's/^port //p' "$work/out")
    [ -n "$port" ] && break
    sleep 0.01
done
if [ -z "$port" ]; then
    fail "the server didn't start"
    cat "$work/err"
    exit 1
fi

url="http://127.0.0.1:$port"
CURL=(curl -sS --max-time 30)
header() { # a name, in a file of headers
    tr -d '\r' <"$2" | sed -n "s/^$1: //Ip" | head -1
}
fetched() { # what to ask for, then curl's arguments. Leaves the body and headers in $work
    local path=$1
    shift
    "${CURL[@]}" -D "$work/head" -o "$work/body" "$@" "$url$path"
}
items() { # how many items are in a file of JSON, or what's wrong with it
    python3 -I -c 'import json,sys
print(len(json.load(open(sys.argv[1]))))' "$1" 2>&1 | tail -1
}
gunzipped() { gzip -dc "$work/body" >"$work/unpacked" 2>"$work/gzip-err" && items "$work/unpacked"; }

fetched '/plain?n=3'
is "the items, as one array" '[{"key":1,"title":"item number 1"},{"key":2,"title":"item number 2"},{"key":3,"title":"item number 3"}]' "$(cat "$work/body")"
is "and it's JSON" "application/json" "$(header content-type "$work/head")"
is "and nothing says it varies, as it can't" "" "$(header vary "$work/head")"

fetched '/plain?n=50000'
is "a big one is all there" 50000 "$(items "$work/body")"
is "and goes in chunks" chunked "$(header transfer-encoding "$work/head")"

fetched '/plain?n=50000' -0
is "HTTP/1.0 gets all of it" 50000 "$(items "$work/body")"
is "without chunks, which it wouldn't understand" "" "$(header transfer-encoding "$work/head")"

fetched '/rows?n=50000' -H 'Accept-Encoding: gzip'
is "gzip when it's asked for" gzip "$(header content-encoding "$work/head")"
is "which any cache has to know" Accept-Encoding "$(header vary "$work/head")"
is "and a gzip program can read it" 50000 "$(gunzipped)"
identity=$("${CURL[@]}" "$url/rows?n=50000" | wc -c)
compressed=$(wc -c <"$work/body")
check "and it's much smaller: $compressed from $identity" [ "$((compressed * 4))" -lt "$identity" ]

fetched '/rows?n=50000'
is "nothing asked for, nothing done" "" "$(header content-encoding "$work/head")"
is "and that's still all of it" 50000 "$(items "$work/body")"
is "and it still says it varies" Accept-Encoding "$(header vary "$work/head")"

negotiated() { # what the client says, and what it should get
    fetched '/choice?n=50000' -H "Accept-Encoding: $1"
    is "\`$1\` gets \`$2\`" "$2" "$(header content-encoding "$work/head")"
}
negotiated 'gzip' gzip
negotiated 'GZIP' gzip
negotiated 'gzip;q=0' ''
negotiated 'gzip; q=0.000' ''
negotiated 'deflate, br' ''
negotiated '*' gzip
negotiated 'gzip;q=0.5, identity' ''
negotiated 'gzip, identity' gzip
negotiated 'x-marks' x-marks
negotiated 'gzip;q=0.5, x-marks;q=0.9' x-marks
negotiated 'x-marks, gzip' gzip
negotiated 'gzip;q=rubbish' ''
fetched '/choice?n=50000' -H 'Accept-Encoding: x-marks'
is "an encoding of a program's own does the work" "!" "$(tail -c 1 "$work/body")"
check "piece by piece" grep -q '^<\[{"key":1' "$work/body"

fetched '/rows?n=100' -H 'Accept-Encoding: gzip'
is "what fits is compressed too" gzip "$(header content-encoding "$work/head")"
is "and read back" 100 "$(gunzipped)"
check "and is an ordinary response, with a length" [ -n "$(header content-length "$work/head")" ]
is "not chunks" "" "$(header transfer-encoding "$work/head")"

fetched '/rows?n=2' -H 'Accept-Encoding: gzip'
is "what's tiny isn't worth it" "" "$(header content-encoding "$work/head")"
is "though it still says it varies" Accept-Encoding "$(header vary "$work/head")"

fetched '/nothing' -H 'Accept-Encoding: gzip'
is "no items is an empty array" '[]' "$(cat "$work/body")"
fetched '/text'
is "items are JSON, so text is quoted" '["a \"quoted\" line\nand another"]' "$(cat "$work/body")"

code=$("${CURL[@]}" -o "$work/body" -w '%{http_code}' "$url/refused")
is "failing early is a refusal" 409 "$code"
check "with the usual answer and no array" grep -q 'refused' "$work/body"

"${CURL[@]}" -o "$work/body" "$url/fails-late" -H 'Accept-Encoding: gzip' 2>"$work/curl-err"
code=$?
is "failing late tells the client it's incomplete" 18 "$code"
check "and says why in the log" grep -q 'a JSON array failed after it had started' "$work/err"

code=$("${CURL[@]}" -I -o "$work/head" -w '%{http_code}' "$url/plain")
is "a HEAD is answered" 200 "$code"
is "with the same type" "application/json" "$(header content-type "$work/head")"

"${CURL[@]}" -N -o "$work/slow" "$url/slow" &
slow=$!
sleep 1.9
is "what's waited a second goes out" '[1,2' "$(cat "$work/slow")"
wait "$slow"
is "and the rest when it comes" '[1,2,3]' "$(cat "$work/slow")"

# A client that leaves part of the way through gives its connection back: the pool only has two, so these would hang.
for _ in 1 2 3 4 5 6; do
    "${CURL[@]}" "$url/rows?n=50000" 2>/dev/null | head -c 100 >/dev/null
done
fetched '/plain?n=3'
is "clients that leave give their connections back" 3 "$(items "$work/body")"

kill -TERM "$pid"
wait "$pid"
if grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error' "$work/err"; then
    fail "a sanitizer had something to say"
    sed 's/^/  | /' "$work/err" | tail -30
else
    pass "the sanitizers had nothing to say"
fi

if [ "$failures" -gt 0 ]; then
    echo "FAILED tests/json_array: $failures"
    sed 's/^/  | /' "$work/err" | tail -20
    exit 1
fi
echo "ok tests/json_array"
