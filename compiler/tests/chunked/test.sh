#!/usr/bin/env bash
# Chunked request bodies, from outside: curl, `fetch.fromPieces` with no length, and requests written out byte for byte, against ordinary routes, which get the
# decoded body, and `.upload` routes, which read it as it arrives. What could smuggle a request past a server in front is each a case of its own, with what's
# left of the connection checked after it: closed, or the request sent after it answered as itself. Each limit just under and just over, bodies cut at every byte,
# clients that never stop, and a differential check against other parsers. It runs under ASan and UBSan with leak checking, and again in `--release`.
set -u
guard_seconds=900
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
work=$PWD/build/chunked
rm -rf "$work"
mkdir -p "$work"
test_area="chunked"
. tests/lib.sh

build/sloppy build --sanitize -o "$work/server" tests/chunked/server.slop || exit 1
build/sloppy build --release -o "$work/server-release" tests/chunked/server.slop || exit 1
build/sloppy build --sanitize -o "$work/client" tests/chunked/client.slop || exit 1
build/sloppy build --release -o "$work/client-release" tests/chunked/client.slop || exit 1
export SLOPPY_CHECK_LEAKS=1
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout "$work/key.pem" -out "$work/cert.pem" -days 2 -subj /CN=localhost -addext subjectAltName=DNS:localhost 2>/dev/null || exit 1

CURL=(curl -sS --max-time 120)
pid=
clean_up() {
    [ -n "$pid" ] && kill -KILL "$pid" 2>/dev/null
    wait 2>/dev/null
}
trap clean_up EXIT

start_server() { # which build
    rm -rf "$work/kept" "$work/tmp"
    mkdir -p "$work/kept" "$work/tmp"
    : >"$work/out"
    "$1" "$work/kept" "$work/tmp" "$work/cert.pem" "$work/key.pem" >"$work/out" 2>"$work/err" &
    pid=$!
    port= wide= tls=
    for _ in $(seq 1 1500); do
        port=$(sed -n 's/^port //p' "$work/out")
        wide=$(sed -n 's/^wide //p' "$work/out")
        tls=$(sed -n 's/^tls //p' "$work/out")
        [ -n "$port" ] && [ -n "$wide" ] && [ -n "$tls" ] && break
        sleep 0.01
    done
    if [ -z "$port" ] || [ -z "$wide" ] || [ -z "$tls" ]; then
        fail "the server didn't start"
        cat "$work/err"
        exit 1
    fi
}

left() { find "$work/tmp" -mindepth 1 | wc -l; } # what's where uploads are saved
nothing_left() {
    for _ in $(seq 1 300); do
        [ "$(left)" = 0 ] && break
        sleep 0.01
    done
    is "nothing is left where files are saved after $1" 0 "$(left)"
}

raw() { printf '%b' "$1" >"$work/request"; } # a request, with `\r\n` and the like written out
around() { { printf '%b' "$1"; cat "$work/form"; printf '%b' "${2:-}"; } >"$work/request"; } # a request with $work/form as its body, and what's after it
sent() { python3 -I tests/chunked/send.py "$1" "$2" "$work/request" "${@:3}"; } # how, and to which port
framed() { python3 -I tests/chunked/frame.py "$@"; }
problem() { printf '%s {"type":"about:blank","title":"%s","status":%s,"code":"%s"}' "$1" "$2" "$1" "$3"; }
BAD="$(problem 400 "Bad Request" bad_request)"$'\nclosed'
saying() { printf '400 {"type":"about:blank","title":"Bad Request","status":400,"code":"bad_request","detail":"%s"}\nclosed' "$1"; } # a 400 the parser says the reason for
BOTH=$(saying 'a body'"'"'s length is said by `Content-Length` or `Transfer-Encoding`, and this has both')
TOO_LARGE="$(problem 413 "Content Too Large" content_too_large)"$'\nclosed'
FIELDS="$(problem 431 "Request Header Fields Too Large" request_header_fields_too_large)"$'\nclosed'
TIMED_OUT=$(problem 408 "Request Timeout" request_timeout)
UPLOAD_TIMED_OUT='408 {"type":"about:blank","title":"Request Timeout","status":408,"code":"upload_timed_out"}'
BAD_CHUNKS='400 {"type":"about:blank","title":"Bad Request","status":400,"code":"upload_malformed","detail":"its chunks aren'"'"'t as RFC 9112 says, or their framing is too long"}'
NEXT='GET /next HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n'
answered() { printf '200 %s\n200 next\nclosed' "$1"; } # what a good request with a body gets, then the one after it on its connection
CHUNKED='Transfer-Encoding: chunked\r\n'

# One request to /echo, then another on the same connection: what, the body, what both get, and the headers that say how the body is framed.
body() {
    raw "POST /echo HTTP/1.1\r\nHost: a\r\n${4-$CHUNKED}\r\n$2$NEXT"
    is "$1" "$3" "$(sent whole "$port")"
}
# The same with the framing headers given.
headed() { body "$1" "$3" "$4" "$2"; }

checks() { # which build these are of
    local build=$1 got
    start_server "$2"
    local url="http://127.0.0.1:$wide" secure="https://localhost:$tls"

    # From curl.
    printf 'hello chunked world' >"$work/a.txt"
    head -c 3000000 /dev/urandom >"$work/b.bin"
    local want_b
    want_b="$(wc -c <"$work/b.bin") $(sha256sum "$work/b.bin" | cut -d' ' -f1)"
    is "$build: curl -H 'Transfer-Encoding: chunked' --data-binary" "hello chunked world" "$("${CURL[@]}" -H 'Transfer-Encoding: chunked' --data-binary @"$work/a.txt" "$url/echo")"
    is "curl -T - from a pipe" "$want_b" "$(cat "$work/b.bin" | "${CURL[@]}" -T - -X POST "$url/sum")"
    is "and over TLS" "$want_b" "$(cat "$work/b.bin" | "${CURL[@]}" --cacert "$work/cert.pem" -T - -X POST "$secure/sum")"
    is "a form in chunks, to an upload route" "f 3000000" "$("${CURL[@]}" -H 'Transfer-Encoding: chunked' -F "f=@$work/b.bin" "$url/count")"
    is "and saved" "f 3000000" "$("${CURL[@]}" -H 'Transfer-Encoding: chunked' -F "f=@$work/b.bin" "$url/save")"
    check "as it was sent" cmp -s "$work/b.bin" "$work/kept/0"
    rm -f "$work"/kept/*
    is "and over TLS" "f 3000000" "$("${CURL[@]}" --cacert "$work/cert.pem" -H 'Transfer-Encoding: chunked' -F "f=@$work/b.bin" "$secure/count")"
    is "over maxBody to another route" 413 "$(cat "$work/b.bin" "$work/b.bin" "$work/b.bin" | "${CURL[@]}" -o /dev/null -w '%{http_code}' -T - -X POST "$url/sum")"
    nothing_left "curl's uploads"

    # What RFC 9112 says a chunked body can be.
    body "the least there is" '0\r\n\r\n' "$(answered '')"
    body "one chunk" '5\r\nhello\r\n0\r\n\r\n' "$(answered hello)"
    body "several" '1\r\nh\r\n2\r\nel\r\n2\r\nlo\r\n0\r\n\r\n' "$(answered hello)"
    body "a size in capitals" 'A\r\n0123456789\r\n0\r\n\r\n' "$(answered 0123456789)"
    body "and in small letters" 'a\r\n0123456789\r\n0\r\n\r\n' "$(answered 0123456789)"
    body "with zeros before it" '0005\r\nhello\r\n000\r\n\r\n' "$(answered hello)"
    body "16 digits" '0000000000000005\r\nhello\r\n0000000000000000\r\n\r\n' "$(answered hello)"
    body "an extension" '5;a\r\nhello\r\n0\r\n\r\n' "$(answered hello)"
    body "with a value" '5;a=b\r\nhello\r\n0;c=d\r\n\r\n' "$(answered hello)"
    body "several" '5;a=b;c;d=e\r\nhello\r\n0\r\n\r\n' "$(answered hello)"
    body "a quoted value" '5;a="b c;\\"d\\\\ \xff"\r\nhello\r\n0\r\n\r\n' "$(answered hello)"
    raw "POST /sum HTTP/1.1\r\nHost: a\r\n${CHUNKED}\r\n6\r\n\r\n\0\xff\r\r\r\n0\r\n\r\n$NEXT"
    is "bytes that aren't text, and line breaks, in a chunk" "$(answered "6 $(printf '\r\n\0\377\r\r' | sha256sum | cut -d' ' -f1)")" "$(sent whole "$port")"
    body "trailers" '5\r\nhello\r\n0\r\nX-Trailer: 1\r\nOther:\r\n\r\n' "$(answered hello)"
    raw "POST /trailer HTTP/1.1\r\nHost: a\r\n${CHUNKED}X-After: 1\r\n\r\n5\r\nhello\r\n0\r\nX-Trailer: 1\r\n\r\n$NEXT"
    is "which a handler doesn't see, nor that the body was chunked, and the rest of the head is as it came" "$(printf '200 Host,X-After none none hello\n200 next\nclosed')" "$(sent whole "$port")"
    raw "POST /heads HTTP/1.1\r\nHost: a\r\nX-Before: 1\r\n${CHUNKED}X-After: 1\r\nContent-Type: multipart/form-data; boundary=XyZ\r\n\r\n0\r\n\r\n"
    is "nor does an upload route's" "$(printf '200 Host,X-Before,X-After,Content-Type none none \nclosed')" "$(sent whole "$port")"
    headed "Chunked in any case" 'Transfer-Encoding: Chunked\r\n' '0\r\n\r\n' "$(answered '')"
    headed "with spaces and tabs around it" 'Transfer-Encoding: \t chunked \t\r\n' '0\r\n\r\n' "$(answered '')"
    raw "POST /next HTTP/1.1\r\nHost: a\r\n${CHUNKED}\r\n0\r\n\r\nPOST /next HTTP/1.1\r\nHost: a\r\n${CHUNKED}\r\n2\r\nhi\r\n0\r\n\r\n$NEXT"
    is "three on one connection, sent at once" $'200 next \n200 next hi\n200 next\nclosed' "$(sent whole "$port")"
    is "and a byte at a time" $'200 next \n200 next hi\n200 next\nclosed' "$(sent bytes "$port")"
    raw "POST /echo HTTP/1.1\r\nHost: a\r\n${CHUNKED}\r\n5\r\nhello\r\n0\r\n\r\nhello$NEXT"
    is "what's after the last chunk is the next request, here with a method of \`helloGET\`" $'200 hello\n'"$(problem 405 "Method Not Allowed" method_not_allowed)"$'\nclosed' "$(sent whole "$port")"
    raw "POST /echo HTTP/1.1\r\nHost: a\r\n${CHUNKED}\r\n5\r\nhello\r\n0\r\n\r\nPOST /next HTTP/1.1\r\nHost: a\r\nContent-Length: 2\r\n\r\nhi$NEXT"
    is "however it's written" $'200 hello\n200 next hi\n200 next\nclosed' "$(sent whole "$port")"
    raw "POST /echo HTTP/1.1\r\nHost: a\r\nExpect: 100-continue\r\nConnection: close\r\n${CHUNKED}\r\n5\r\nhello\r\n0\r\n\r\n"
    is "a client that asks first is told to go on" $'continue\n200 hello\nclosed' "$(sent expect "$port")"

    # What could be framed another way by a server in front, which is refused with the connection closed, so the request after it is never read.
    headed "Transfer-Encoding and Content-Length" 'Content-Length: 5\r\nTransfer-Encoding: chunked\r\n' '5\r\nhello\r\n0\r\n\r\n' "$BOTH"
    headed "the other way round" 'Transfer-Encoding: chunked\r\nContent-Length: 0\r\n' '0\r\n\r\n' "$BOTH"
    headed "chunked, then another coding" 'Transfer-Encoding: chunked, gzip\r\n' '0\r\n\r\n' "$BAD"
    headed "a coding that isn't chunked" 'Transfer-Encoding: gzip\r\n' '0\r\n\r\n' "$BAD"
    headed "identity" 'Transfer-Encoding: identity\r\n' '0\r\n\r\n' "$BAD"
    headed "chunked twice" 'Transfer-Encoding: chunked, chunked\r\n' '0\r\n\r\n' "$BAD"
    headed "chunked twice, on two lines" 'Transfer-Encoding: chunked\r\nTransfer-Encoding: chunked\r\n' '0\r\n\r\n' "$BAD"
    headed "chunked, and another coding on a line after it" 'Transfer-Encoding: chunked\r\nTransfer-Encoding: gzip\r\n' '0\r\n\r\n' "$BAD"
    headed "another coding first" 'Transfer-Encoding: gzip, chunked\r\n' '0\r\n\r\n' "$BAD"
    headed "on a line of its own" 'Transfer-Encoding: gzip\r\nTransfer-Encoding: chunked\r\n' '0\r\n\r\n' "$BAD"
    headed "nothing" 'Transfer-Encoding:\r\n' '0\r\n\r\n' "$BAD"
    headed "an empty item before it" 'Transfer-Encoding: , chunked\r\n' '0\r\n\r\n' "$BAD"
    headed "and after it" 'Transfer-Encoding: chunked,\r\n' '0\r\n\r\n' "$BAD"
    headed "a parameter" 'Transfer-Encoding: chunked;q=1\r\n' '0\r\n\r\n' "$BAD"
    headed "in quotes" 'Transfer-Encoding: "chunked"\r\n' '0\r\n\r\n' "$BAD"
    headed "with a space inside it" 'Transfer-Encoding: chun ked\r\n' '0\r\n\r\n' "$BAD"
    headed "a word that ends like it" 'Transfer-Encoding: xchunked\r\n' '0\r\n\r\n' "$BAD"
    headed "with a control character after it" 'Transfer-Encoding: chunked\x0b\r\n' '0\r\n\r\n' "$BAD"
    headed "folded onto the next line" 'Transfer-Encoding: gzip,\r\n chunked\r\n' '0\r\n\r\n' "$BAD"
    headed "or all of it there" 'Transfer-Encoding:\r\n chunked\r\n' '0\r\n\r\n' "$BAD"
    headed "a space before its colon" 'Transfer-Encoding : chunked\r\n' '0\r\n\r\n' "$BAD"
    headed "ended by a bare LF" 'Transfer-Encoding: chunked\n' '0\r\n\r\n' "$(saying 'a line ends with CRLF, and this has an LF alone')"
    raw "POST /echo HTTP/1.0\r\nHost: a\r\nConnection: keep-alive\r\n${CHUNKED}\r\n0\r\n\r\n$NEXT"
    is "HTTP/1.0 with Transfer-Encoding" "$(saying 'HTTP/1.0 has no `Transfer-Encoding`')" "$(sent whole "$port")"
    # The request line in its absolute form, which a proxy sends.
    raw "GET http://a/next HTTP/1.1\r\nHost: a\r\n\r\nGET HTTPS://a:8080/next?x=1 HTTP/1.1\r\nHost: a:8080\r\n\r\n$NEXT"
    is "the absolute form, routed by its path" $'200 next\n200 next\n200 next\nclosed' "$(sent whole "$port")"
    # Whose host has to be the `Host` header's, as `:authority` has to be `host`'s over HTTP/2: the handler is told one, and a request naming two can't say which.
    raw "GET http://Public.Example/host HTTP/1.1\r\nHost: public.example\r\n\r\n$NEXT"
    is "and with the host in the Host header, in other letters, the handler is told the Host header" $'200 public.example\n200 next\nclosed' "$(sent whole "$port")"
    TWO_HOSTS=$(saying "a request's target names one host and its \`Host\` header another")
    raw "GET http://public.example/host HTTP/1.1\r\nHost: internal.example\r\n\r\n$NEXT"
    is "and with another host in the Host header, it's refused" "$TWO_HOSTS" "$(sent whole "$port")"
    raw "GET http://a:8080/host HTTP/1.1\r\nHost: a\r\n\r\n$NEXT"
    is "as it is with a port in one and not the other" "$TWO_HOSTS" "$(sent whole "$port")"
    raw "GET http://a/host HTTP/1.1\r\nHost: b\r\nHost: a\r\n\r\n$NEXT"
    is "and with two Host headers, the first another host" "$TWO_HOSTS" "$(sent whole "$port")"
    raw "GET http://a HTTP/1.1\r\nHost: a\r\n\r\n"
    is "and one with no path" "$BAD" "$(sent whole "$port")"
    body "a sign before the size" '+5\r\nhello\r\n0\r\n\r\n' "$BAD"
    body "a minus" '-5\r\nhello\r\n0\r\n\r\n' "$BAD"
    body "0x before it" '0x5\r\nhello\r\n0\r\n\r\n' "$BAD"
    body "a space before it" ' 5\r\nhello\r\n0\r\n\r\n' "$BAD"
    body "and after it" '5 \r\nhello\r\n0\r\n\r\n' "$BAD"
    body "a tab after it" '5\t\r\nhello\r\n0\r\n\r\n' "$BAD"
    body "a space inside it" '1 0\r\n0123456789abcdef\r\n0\r\n\r\n' "$BAD"
    body "an underscore inside it" '1_0\r\n0123456789abcdef\r\n0\r\n\r\n' "$BAD"
    body "no size at all" '\r\nhello\r\n0\r\n\r\n' "$BAD"
    body "a size that isn't hex" 'g\r\nhello\r\n0\r\n\r\n' "$BAD"
    body "17 digits" '00000000000000005\r\nhello\r\n0\r\n\r\n' "$BAD"
    body "past 64 bits" '10000000000000005\r\nhello\r\n0\r\n\r\n' "$BAD"
    body "the most 64 bits hold" 'ffffffffffffffff\r\nhello\r\n0\r\n\r\n' "$TOO_LARGE"
    body "a chunk longer than its size" '5\r\nhelloX\r\n0\r\n\r\n' "$BAD"
    body "and shorter" '5\r\nhell\r\n0\r\n\r\n' "$BAD"
    body "no CRLF after a chunk" '5\r\nhello0\r\n\r\n' "$BAD"
    body "only a CR after it" '5\r\nhello\r0\r\n\r\n' "$BAD"
    body "only an LF after it" '5\r\nhello\n0\r\n\r\n' "$BAD"
    body "a size line ended by an LF" '5\nhello\r\n0\r\n\r\n' "$BAD"
    body "or by a CR" '5\rhello\r\n0\r\n\r\n' "$BAD"
    body "the last chunk ended by an LF" '5\r\nhello\r\n0\n\r\n' "$BAD"
    body "the empty line after it an LF" '5\r\nhello\r\n0\r\n\n' "$BAD"
    body "a trailer ended by an LF" '0\r\nX-A: 1\n\r\n' "$BAD"
    body "0 without the empty line after it" '5\r\nhello\r\n0\r\n' "$BAD"
    body "an extension with no name" '5;\r\nhello\r\n0\r\n\r\n' "$BAD"
    body "or with only a value" '5;=b\r\nhello\r\n0\r\n\r\n' "$BAD"
    body "with no value after its =" '5;a=\r\nhello\r\n0\r\n\r\n' "$BAD"
    body "with a space in its value" '5;a=b c\r\nhello\r\n0\r\n\r\n' "$BAD"
    body "two names with a space between" '5;a b\r\nhello\r\n0\r\n\r\n' "$BAD"
    body "a space after it" '5;a \r\nhello\r\n0\r\n\r\n' "$BAD"
    # RFC 9112 allows these, and Node and Go refuse them, as this does: no client sends them.
    body "a space before its ;" '5 ;a\r\nhello\r\n0\r\n\r\n' "$BAD"
    body "a tab after its ;" '5;\ta\r\nhello\r\n0\r\n\r\n' "$BAD"
    body "a space after the last chunk's" '0 ;a\r\n\r\n' "$BAD"
    body "spaces around its =" '5;a = b\r\nhello\r\n0\r\n\r\n' "$BAD"
    body "a quote that isn't closed" '5;a="b\r\nhello\r\n0\r\n\r\n' "$BAD"
    body "something after a quoted value" '5;a="b"c\r\nhello\r\n0\r\n\r\n' "$BAD"
    body "a control character in one" '5;a="\x01"\r\nhello\r\n0\r\n\r\n' "$BAD"
    body "a NUL in one" '5;a\0\r\nhello\r\n0\r\n\r\n' "$BAD"
    body "an escaped line break in one" '5;a="\\\r\n"\r\nhello\r\n0\r\n\r\n' "$BAD"
    body "a trailer with no colon" '0\r\nX-A\r\n\r\n' "$BAD"
    body "or with no name" '0\r\n: 1\r\n\r\n' "$BAD"
    body "folded" '0\r\nX-A: 1\r\n 2\r\n\r\n' "$BAD"
    body "or starting with a space" '0\r\n X-A: 1\r\n\r\n' "$BAD"
    body "a control character in one" '0\r\nX-A: 1\x01\r\n\r\n' "$BAD"
    body "a request where a trailer would be" '0\r\n' "$BAD"

    # Each limit, just under and just over: 1000 for the body, 1024 for the trailers, as for a head, 4096 for a size line and 16 KiB of framing beyond what
    # the data allows, as Go has it: 16 bytes for each chunk and two for each byte of it.
    local x1000 pad
    x1000=$(printf '%1000s' '' | tr ' ' x)
    body "a chunk of 1000" "3e8\r\n$x1000\r\n0\r\n\r\n" "$(answered "$x1000")"
    raw "POST /echo HTTP/1.1\r\nHost: a\r\n${CHUNKED}\r\n3e9\r\n"
    is "a chunk of 1001 is refused as soon as its size has arrived" "$TOO_LARGE" "$(sent whole "$port")"
    body "chunks that come to 1000" "258\r\n${x1000:0:600}\r\n190\r\n${x1000:0:400}\r\n0\r\n\r\n" "$(answered "$x1000")"
    body "and to 1001" "258\r\n${x1000:0:600}\r\n191\r\n${x1000:0:401}\r\n0\r\n\r\n" "$TOO_LARGE"
    body "1000 chunks of a byte" "$(printf '1\\r\\nx\\r\\n%.0s' $(seq 1000))0\r\n\r\n" "$(answered "$x1000")"
    body "and 1001" "$(printf '1\\r\\nx\\r\\n%.0s' $(seq 1001))0\r\n\r\n" "$TOO_LARGE"
    pad=$(printf '%*s' $((4096 - 4)) '' | tr ' ' e) # `1;`, then that, then CRLF
    body "a size line of 4096" "1;$pad\r\nx\r\n0\r\n\r\n" "$(answered x)"
    body "and of 4097" "1;${pad}e\r\nx\r\n0\r\n\r\n" "$BAD"
    raw "POST /echo HTTP/1.1\r\nHost: a\r\n${CHUNKED}\r\n1;${pad}ee"
    is "which is refused before it ends" "$BAD" "$(sent whole "$port")"
    # Each of these is 1 more than its chunk allows for, which adds up as Go has it, to the byte.
    local ones
    ones=$(printf '1;aaaaaaaaaaaaa\\r\\nx\\r\\n%.0s' $(seq 16384))
    raw "POST /sum HTTP/1.1\r\nHost: a\r\n${CHUNKED}\r\n${ones}0\r\n\r\n$NEXT"
    is "16,384 chunks, each a byte over" "$(answered "16384 $(printf '%16384s' '' | tr ' ' x | sha256sum | cut -d' ' -f1)")" "$(sent whole "$wide")"
    raw "POST /sum HTTP/1.1\r\nHost: a\r\n${CHUNKED}\r\n${ones}1;aaaaaaaaaaaaa\r\nx\r\n0\r\n\r\n$NEXT"
    is "and 16,385" "$BAD" "$(sent whole "$wide")"
    # Each of these is 2048 more than its chunk allows for.
    pad=$(printf '%*s' $((2064 - 4)) '' | tr ' ' e)
    body "eight chunks of a byte, each with 2 KiB of extensions" "$(printf "1;$pad\\\\r\\\\nx\\\\r\\\\n%.0s" $(seq 8))0\r\n\r\n" "$(answered xxxxxxxx)"
    body "and nine" "$(printf "1;$pad\\\\r\\\\nx\\\\r\\\\n%.0s" $(seq 9))0\r\n\r\n" "$BAD"
    pad=$(printf '%*s' $((1024 - 15)) '' | tr ' ' t) # `X-Trailer: `, then that, then CRLF and the empty line's
    body "trailers of 1024 bytes" "0\r\nX-Trailer: $pad\r\n\r\n" "$(answered '')"
    body "and of 1025" "0\r\nX-Trailer: ${pad}t\r\n\r\n" "$FIELDS"
    raw "POST /echo HTTP/1.1\r\nHost: a\r\n${CHUNKED}\r\n0\r\nX-Trailer: ${pad}tttt"
    is "which are refused before they end" "$FIELDS" "$(sent whole "$port")"

    # Clients that never stop, and ones that are slow.
    is "one-byte chunks for ever, as fast as they're taken" "$(problem 413 "Content Too Large" content_too_large)" "$(python3 -I tests/chunked/send.py flood "$port" /echo bytes)"
    is "extensions for ever" "$(problem 400 "Bad Request" bad_request)" "$(python3 -I tests/chunked/send.py flood "$port" /echo extensions)"
    is "trailers for ever" "$(problem 431 "Request Header Fields Too Large" request_header_fields_too_large)" "$(python3 -I tests/chunked/send.py flood "$port" /echo trailers)"
    is "a byte every 50 ms takes no more than readTimeout" "$TIMED_OUT" "$(python3 -I tests/chunked/send.py drip "$port" /echo)"
    is "to an upload route, one-byte chunks for ever go over its maxTotal" '413 {"type":"about:blank","title":"Content Too Large","status":413,"code":"upload_too_large","limit":"maxTotal","max":600}' "$(python3 -I tests/chunked/send.py flood "$port" /small bytes)"
    is "or its timeout" "$UPLOAD_TIMED_OUT" "$(python3 -I tests/chunked/send.py flood "$port" /slowly bytes)"
    is "extensions for ever" "$BAD_CHUNKS" "$(python3 -I tests/chunked/send.py flood "$port" /count extensions)"
    is "trailers for ever" "$BAD_CHUNKS" "$(python3 -I tests/chunked/send.py flood "$port" /count trailers)"
    is "a byte every 50 ms for ever" "$UPLOAD_TIMED_OUT" "$(python3 -I tests/chunked/send.py drip "$port" /slowly)"
    raw "POST /echo HTTP/1.1\r\nHost: a\r\n${CHUNKED}\r\n5\r\nhel"
    is "a body that stops coming" "$TIMED_OUT"$'\nclosed' "$(CHUNKED_WAIT=5 sent whole "$port")"

    # Cut wherever it can be, as it would be by the network, and cut short.
    raw "POST /echo HTTP/1.1\r\nHost: a\r\nConnection: close\r\n${CHUNKED}\r\n5;a=\"b\"\r\nhello\r\n1\r\n \r\n0\r\nX-T: 1\r\n\r\n"
    local small="200 hello "$'\nclosed'
    is "a small one in one go" "$small" "$(sent whole "$port")"
    is "a byte at a time" "$small" "$(sent bytes "$port")"
    is "cut in two at each byte" "$(($(wc -c <"$work/request") - 1)) cuts"$'\n'"$small" "$(sent cuts "$port")"
    is "and cut short at each, which is never answered" "$(($(wc -c <"$work/request") - 1)) ends"$'\nclosed' "$(sent ends "$port")"

    # To an upload route, which reads it as it arrives.
    local form='--XyZ\r\nContent-Disposition: form-data; name="a"\r\n\r\nhello\r\n--XyZ\r\nContent-Disposition: form-data; name="b"; filename="b"\r\n\r\n0123456789\r\n--XyZ--\r\n'
    local upload="POST /count HTTP/1.1\r\nHost: a\r\nContent-Type: multipart/form-data; boundary=XyZ\r\n${CHUNKED}\r\n"
    local closing="POST /count HTTP/1.1\r\nHost: a\r\nConnection: close\r\nContent-Type: multipart/form-data; boundary=XyZ\r\n${CHUNKED}\r\n"
    printf '%b' "$form" | framed 7 ';x=y' 'X-T: 1\r\n' >"$work/form"
    around "$upload" "$NEXT"
    is "a form in chunks, with another request after it" $'200 a 5\nb 10\n200 next\nclosed' "$(sent whole "$port")"
    is "a byte at a time" $'200 a 5\nb 10\n200 next\nclosed' "$(sent bytes "$port")"
    # To a route that reads its body a piece at a time, which starts with what came with the head too.
    around "POST /pieces HTTP/1.1\r\nHost: a\r\n${CHUNKED}\r\n" "$NEXT"
    is "a body in chunks read a piece at a time, with another request after it" "200 $(printf '%b' "$form" | wc -c) bytes"$'\n200 next\nclosed' "$(sent whole "$port")"
    around "$closing"
    is "cut in two at each byte" "$(($(wc -c <"$work/request") - 1)) cuts"$'\n200 a 5\nb 10\nclosed' "$(sent cuts "$port")"
    is "and cut short at each, where the route sees it end too soon" "$(($(wc -c <"$work/request") - 1)) ends"$'\n400 {"type":"about:blank","title":"Bad Request","status":400,"code":"upload_cut_short","detail":"the client went away before it had sent all of it"}\nclosed\nclosed' "$(sent ends "$port")"
    printf '%b' "$form" | framed 1 >"$work/form"
    around "$upload" "$NEXT"
    is "in chunks of a byte" $'200 a 5\nb 10\n200 next\nclosed' "$(sent whole "$port")"
    around "POST /count HTTP/1.1\r\nHost: a\r\nExpect: 100-continue\r\nConnection: close\r\nContent-Type: multipart/form-data; boundary=XyZ\r\n${CHUNKED}\r\n"
    is "a client that asks first is told to go on" $'continue\n200 a 5\nb 10\nclosed' "$(sent expect "$port")"
    raw "${upload}7\r\n--XyZ\r\n\r\n0\r\n\r\n$NEXT"
    is "a form that's cut short is the last on its connection" '400 {"type":"about:blank","title":"Bad Request","status":400,"code":"upload_malformed","detail":"the body ends inside a part'"'"'s headers"}'$'\nclosed' "$(sent whole "$port")"
    raw "${upload}5\r\n--XyZ\r\n5\r\nhelloX\r\n0\r\n\r\n$NEXT"
    is "and so is one with broken chunks" "$BAD_CHUNKS"$'\nclosed' "$(sent whole "$port")"
    raw "${upload}5\r\n--XyZ\r\n5 \r\nhello\r\n0\r\n\r\n$NEXT"
    is "such as a size with a space after it" "$BAD_CHUNKS"$'\nclosed' "$(sent whole "$port")"
    raw "POST /count HTTP/1.1\r\nHost: a\r\nContent-Type: multipart/form-data; boundary=XyZ\r\nContent-Length: 5\r\n${CHUNKED}\r\n0\r\n\r\n$NEXT"
    is "and with Content-Length too it's refused before the route" "$BOTH" "$(sent whole "$port")"
    local part='--XyZ\r\nContent-Disposition: form-data; name="a"\r\n\r\n'
    pad=$(printf '%*s' $((600 - $(printf '%b' "$part"'\r\n--XyZ--\r\n' | wc -c))) '' | tr ' ' p)
    printf '%b' "$part$pad"'\r\n--XyZ--\r\n' | framed 100 >"$work/form"
    around "POST /small HTTP/1.1\r\nHost: a\r\nContent-Type: multipart/form-data; boundary=XyZ\r\n${CHUNKED}\r\n" "$NEXT"
    is "a form of 600 bytes to a route whose maxTotal is 600" "200 a ${#pad}"$'\n200 next\nclosed' "$(sent whole "$port")"
    printf '%b' "$part${pad}p"'\r\n--XyZ--\r\n' | framed 100 >"$work/form"
    around "POST /small HTTP/1.1\r\nHost: a\r\nContent-Type: multipart/form-data; boundary=XyZ\r\n${CHUNKED}\r\n" "$NEXT"
    is "and of 601" '413 {"type":"about:blank","title":"Content Too Large","status":413,"code":"upload_too_large","limit":"maxTotal","max":600}'$'\nclosed' "$(sent whole "$port")"
    nothing_left "the forms in chunks"

    # `fetch`, sending pieces with no length.
    "$work/client${3:-}" "$url" "http://127.0.0.1:$port" "$work/cert.pem" "$secure" >"$work/client.out" 2>"$work/client.err"
    is "fetch's client ends well" 0 $?
    is "with nothing on standard error" "" "$(cat "$work/client.err")"
    grep -v '^ok ' "$work/client.out" | while read -r line; do fail "fetch: $line"; done
    is "fetch sends bodies in chunks: every check passed" 14 "$(grep -c '^ok ' "$work/client.out")"
    rm -f "$work"/kept/*
    nothing_left "fetch's uploads"

    if [ "$build" = release ] && [ -r "/proc/$pid/status" ]; then
        # Far more than is ever held. A hole, so it costs no disk here.
        hwm() { awk '/^VmHWM:/ { print $2 }' "/proc/$pid/status"; }
        local before after
        truncate -s 300M "$work/sparse"
        before=$(hwm)
        is "300 MiB from curl, in chunks" 'f 314572800' "$("${CURL[@]}" -H 'Transfer-Encoding: chunked' -F "f=@$work/sparse" "$url/count")"
        after=$(hwm)
        check "with the server's memory where it was: $before kB before and $after kB at most since" [ $((after - before)) -lt 4096 ]
        rm -f "$work/sparse"
        "$work/client-release" "$url" "http://127.0.0.1:$port" "$work/cert.pem" "$secure" big 314572800 >"$work/client.out" 2>&1
        is "300 MiB from fetch, in chunks, over HTTP and TLS" $'ok a big upload in chunks\nok and over TLS' "$(grep -v '^peak' "$work/client.out")"
        local peak
        peak=$(sed -n 's/^peak //p' "$work/client.out")
        check "without fetch holding it: $peak kB at most" [ "${peak:-999999}" -lt 20000 ]
        after=$(hwm)
        check "nor the server: $before kB before and $after kB at most since" [ $((after - before)) -lt 4096 ]
    fi

    # A second opinion on which bodies are whole, against Python's chunked reader, and Node's if it's here.
    python3 -I tests/chunked/differ.py "$port" >"$work/differ.out" 2>&1
    is "$build: what's read, against other readers" 0 $?
    while read -r line; do pass "$line"; done < <(grep '^agreed' "$work/differ.out")
    grep -v '^agreed' "$work/differ.out" | while read -r line; do echo "  $line"; done

    is "the server is asked to stop" stopping "$("${CURL[@]}" "$url/stop")"
    wait "$pid"
    is "$build: it stops cleanly, with nothing leaked" 0 $?
    pid=
    is "with nothing on standard error" "" "$(cat "$work/err")"
}

checks sanitized "$work/server"
# A mutation run only needs one of them.
[ -n "${SLOPPY_CHUNKED_ONE_RUN:-}" ] || checks release "$work/server-release" -release
finish_tests
