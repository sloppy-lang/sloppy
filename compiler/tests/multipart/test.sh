#!/usr/bin/env bash
# `multipart/form-data` from outside: `.upload` routes against curl, against requests written out a byte at a time and cut wherever they can be, and against `fetch`'s
# own `upload`. Every body goes to two servers: one that has read it by the time the route runs, and one that reads none, so the route reads it from the connection as it
# arrives, and the big ones go over TLS too. It's what's malformed, each limit just under and just over, files of hundreds of megabytes with the server's memory measured, clients that stop halfway, and
# nothing left where files are saved after any of it. It runs under ASan and UBSan with leak checking, and again in `--release`.
set -u
guard_seconds=900
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
work=$PWD/build/multipart
rm -rf "$work"
mkdir -p "$work"
test_area="multipart"
. tests/lib.sh

build/sloppy build --sanitize -o "$work/server" tests/multipart/server.slop || exit 1
build/sloppy build --release -o "$work/server-release" tests/multipart/server.slop || exit 1
build/sloppy build --sanitize -o "$work/client" tests/multipart/client.slop || exit 1
build/sloppy build --release -o "$work/client-release" tests/multipart/client.slop || exit 1
build/sloppy build --sanitize -o "$work/h2client" tests/multipart/h2client.slop || exit 1
build/sloppy build --release -o "$work/h2client-release" tests/multipart/h2client.slop || exit 1
build/sloppy build --sanitize -o "$work/http_upload" tests/run/http_upload.slop || exit 1
build/sloppy build --sanitize -o "$work/tmpdir" tests/multipart/tmpdir.slop || exit 1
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
    port= stream= held= typed= tls=
    for _ in $(seq 1 1500); do
        port=$(sed -n 's/^port //p' "$work/out")
        stream=$(sed -n 's/^stream //p' "$work/out")
        held=$(sed -n 's/^held //p' "$work/out")
        typed=$(sed -n 's/^typed //p' "$work/out")
        tls=$(sed -n 's/^tls //p' "$work/out")
        [ -n "$port" ] && [ -n "$stream" ] && [ -n "$held" ] && [ -n "$typed" ] && [ -n "$tls" ] && break
        sleep 0.01
    done
    if [ -z "$port" ] || [ -z "$stream" ] || [ -z "$held" ] || [ -z "$typed" ] || [ -z "$tls" ]; then
        fail "the server didn't start"
        cat "$work/err"
        exit 1
    fi
    url="http://127.0.0.1:$port"
}

left() { find "$work/tmp" -mindepth 1 | wc -l; } # how many files and directories are where uploads are saved
nothing_left() { # what was just done, which may take the server a moment to hear the end of
    for _ in $(seq 1 300); do
        [ "$(left)" = 0 ] && break
        sleep 0.01
    done
    is "nothing is left where files are saved after $1" 0 "$(left)"
}

request() { # the path, the Content-Type or nothing for none, and the file with the body: writes it all to $work/request
    local length
    length=$(wc -c <"$3")
    {
        printf 'POST %s HTTP/1.1\r\nHost: test\r\n' "$1"
        [ -n "$2" ] && printf 'Content-Type: %s\r\n' "$2"
        printf 'Content-Length: %s\r\n\r\n' "$((length))"
        cat "$3"
    } >"$work/request"
}
sent() { python3 -I tests/multipart/send.py "$1" "$2" "$work/request" "${@:3}"; } # how, and to which port
body() { printf '%b' "$1" >"$work/body"; } # a body, with `\r\n` and the like written out

B=XyZ
TYPE="multipart/form-data; boundary=$B"
malformed() { printf '400\n{"type":"about:blank","title":"Bad Request","status":400,"code":"upload_malformed","detail":"%s"}' "$1"; }
too_large() { printf '413\n{"type":"about:blank","title":"Content Too Large","status":413,"code":"upload_too_large","limit":"%s","max":%s}' "$1" "$2"; }
NOT_MULTIPART=$'415\n{"type":"about:blank","title":"Unsupported Media Type","status":415,"code":"not_multipart"}'

parts() { # what, the Content-Type, the body, what both servers should say, and the path if it isn't /parts
    body "$3"
    request "${5:-/parts}" "$2" "$work/body"
    is "$1" "$4" "$(sent whole "$port")"
    is "$1, read as it arrives" "$4" "$(sent whole "$stream")"
}

one() { printf -- '--%s\\r\\nContent-Disposition: form-data; %s\\r\\n\\r\\n%s\\r\\n' "$B" "$1" "$2"; } # a part, by what its Content-Disposition says and what's in it
END="--$B--\\r\\n"

checks() { # which build these are of
    local build=$1 got want
    start_server "$2"

    # Real uploads, as curl sends them.
    printf 'file content\n' >"$work/a.txt"
    head -c 300000 /dev/urandom >"$work/b.bin"
    : >"$work/empty"
    head -c 2097152 /dev/zero >"$work/c.bin" # big enough that curl asks before it sends
    got=$("${CURL[@]}" -F title=hello -F "file=@$work/a.txt;type=text/plain" "$url/parts")
    is "$build: curl sends a field and a file" $'"title" - - 5 "hello"\n"file" "a.txt" "text/plain" 13 "file content\\n"' "$got"
    got=$("${CURL[@]}" -F "file=@$work/a.txt;filename=../../etc/passwd" "$url/parts")
    is "a file name with a path in it is only its last part" '"file" "passwd" "text/plain" 13 "file content\n"' "$got"
    got=$("${CURL[@]}" -F "one=@$work/empty" -F "two=@$work/a.txt" -F "two=@$work/a.txt" "$url/parts" | cut -d' ' -f1-4)
    is "an empty file, and two under one name" $'"one" "empty" "application/octet-stream" 0\n"two" "a.txt" "text/plain" 13\n"two" "a.txt" "text/plain" 13' "$got"
    got=$("${CURL[@]}" -X PUT -F a=1 "$url/put")
    is "a route for another method" '"a" - - 1 "1"' "$got"

    got=$("${CURL[@]}" -F title=hello -F "one=@$work/b.bin" -F "two=@$work/a.txt" "$url/save")
    is "a body over the server's maxBody is read by its route, and its files saved" "300000 \"b.bin\" 13 \"a.txt\"" "$(echo "$got" | cut -d' ' -f2- | tr '\n' ' ' | sed 's/ $//')"
    check "the first is what was sent" cmp -s "$work/b.bin" "$work/kept/0"
    check "and the second" cmp -s "$work/a.txt" "$work/kept/1"
    case $(echo "$got" | head -1 | cut -d' ' -f1) in
    "$work"/tmp/sloppy-upload-??????/0) pass "a file is saved under a name the client had no say in" ;;
    *) fail "a file is saved under a name the client had no say in: $got" ;;
    esac
    nothing_left "files were moved"
    is "the files are private to whoever runs the server" "600" "$(stat -c %a "$work/kept/0")"

    got=$("${CURL[@]}" -F "one=@$work/b.bin" -F "two=@$work/a.txt" "$url/drop")
    is "files that aren't moved are saved all the same" "300000 13" "$(echo "$got" | cut -d' ' -f2 | tr '\n' ' ' | sed 's/ $//')"
    check "and are gone once the handler has returned" [ ! -e "$(echo "$got" | head -1 | cut -d' ' -f1)" ]
    nothing_left "files were left"
    got=$("${CURL[@]}" -F "one=@$work/b.bin" -F x=y "$url/count")
    is "a part can be read a piece at a time instead" $'one 300000 pieces\nx 1 piece' "$got"
    nothing_left "nothing was saved"
    is "a handler that panics after saving is a 500" 500 "$("${CURL[@]}" -o /dev/null -w '%{http_code}' -F "one=@$work/b.bin" "$url/panic")"
    nothing_left "a panic"
    is "and after saving a small one" 500 "$("${CURL[@]}" -o /dev/null -w '%{http_code}' -F "one=@$work/a.txt" "$url/panic")"
    nothing_left "a panic with the body read beforehand"

    # Over TLS, where what's read from the connection is what OpenSSL has made of it.
    local secure="https://localhost:$tls"
    rm -f "$work"/kept/*
    got=$("${CURL[@]}" --cacert "$work/cert.pem" -F title=hello -F "one=@$work/b.bin" -F "two=@$work/c.bin" "$secure/save" | cut -d' ' -f2- | tr '\n' ' ' | sed 's/ $//')
    is "over TLS, a body its route reads as it arrives" '300000 "b.bin" 2097152 "c.bin"' "$got"
    check "is what was sent" cmp -s "$work/b.bin" "$work/kept/0"
    check "all of it" cmp -s "$work/c.bin" "$work/kept/1"
    rm -f "$work"/kept/*
    is "and to another route it's a 413" 413 "$("${CURL[@]}" --cacert "$work/cert.pem" -o /dev/null -w '%{http_code}' -F "one=@$work/c.bin" "$secure/plain")"
    is "a small one is read as any body is" '"a" - - 1 "1"' "$("${CURL[@]}" --cacert "$work/cert.pem" -F a=1 "$secure/parts")"
    nothing_left "uploads over TLS"

    # To any other route, a body over maxBody is what it always was, and curl is told so before it has sent it.
    got=$("${CURL[@]}" -o "$work/answer" -w '%{http_code} %{size_upload}' -F "one=@$work/c.bin" "$url/plain")
    is "a route that isn't an upload doesn't get a body over maxBody" 413 "${got%% *}"
    check "and curl, which asked first, never sent it: ${got##* } bytes" [ "${got##* }" -lt 10000 ]
    is "as the server's own 413" '{"type":"about:blank","title":"Content Too Large","status":413,"code":"content_too_large"}' "$(cat "$work/answer")"
    request /plain "$TYPE" "$work/b.bin"
    is "nor from a client that doesn't ask" "413" "$(sent whole "$port" | head -1)"
    request /nowhere "$TYPE" "$work/b.bin"
    is "nor does a path with no route" "413" "$(sent whole "$port" | head -1)"
    { printf 'GET /parts HTTP/1.1\r\nHost: test\r\nContent-Type: %s\r\nContent-Length: 300000\r\n\r\n' "$TYPE"; cat "$work/b.bin"; } >"$work/request"
    is "nor an upload's path by another method" "413" "$(sent whole "$port" | head -1)"
    got=$("${CURL[@]}" -F "one=@$work/a.txt" "$url/plain")
    check "a small body to another route is that route's to read: $got bytes" [ "$got" -gt 13 ]
    request /limits "$TYPE" "$work/b.bin"
    is "an upload route has its own limit on the whole body" "$(too_large maxTotal 600)" "$(sent whole "$port")"
    got=$("${CURL[@]}" -o /dev/null -w '%{http_code} %{size_upload}' -F "one=@$work/c.bin" "$url/limits")
    check "and a client that asks first is told before it sends: $got" [ "${got%% *}" = 413 ] && [ "${got##* }" -lt 10000 ]
    request /parts "application/octet-stream" "$work/b.bin"
    is "a big body that isn't a form" "$NOT_MULTIPART" "$(sent whole "$port")"

    got=$("${CURL[@]}" -o "$work/answer" -w '%{http_code} %{size_upload}' -F "one=@$work/c.bin" "$url/refuse")
    is "a handler that turns an upload away before reading it" "403 not you" "${got%% *} $(cat "$work/answer")"
    check "does so before a client that asks first has sent it: ${got##* } bytes" [ "${got##* }" -lt 10000 ]

    # Content that's nothing but lines that start like a boundary costs what any other content does.
    local like
    like=$(printf '%.0s\\r\\n--XyZq' 1 2 3 4 5 6 7 8 9 10 11 12)
    body "$(one 'name="a"' "$like")$END"
    request /parts "$TYPE" "$work/body"
    want=$'200\n"a" - - 96 "'"$like"'"'
    is "lines that start like a boundary, one after another" "$want" "$(sent whole "$port")"
    is "and cut in two at each byte" "$(($(wc -c <"$work/body") - 1)) cuts"$'\n'"$want" "$(sent cuts "$stream")"
    python3 -I -c 'import sys; sys.stdout.buffer.write(b"\r\n--XyZq" * 250000)' >"$work/like.content"
    {
        printf -- '--%s\r\nContent-Disposition: form-data; name="f"; filename="like"\r\n\r\n' "$B"
        cat "$work/like.content"
        printf -- '\r\n--%s--\r\n' "$B"
    } >"$work/like"
    request /save "$TYPE" "$work/like"
    rm -f "$work"/kept/*
    if [ -r "/proc/$pid/stat" ]; then
        cpu() { awk '{ print $14 + $15 }' "/proc/$pid/stat"; } # the server's time on a processor, in hundredths of a second
        local spent
        spent=$(cpu)
        is "2 MB of them is saved" '2000000 "like"' "$(sent whole "$port" | tail -1 | cut -d' ' -f2-)"
        spent=$(($(cpu) - spent))
        check "in the time anything else takes: $spent hundredths of a second of the server's" [ "$spent" -lt 150 ]
    else
        is "2 MB of them is saved" '2000000 "like"' "$(sent whole "$port" | tail -1 | cut -d' ' -f2-)"
    fi
    check "and is what was sent" cmp -s "$work/like.content" "$work/kept/0"
    rm -f "$work"/kept/*
    # The same lines, 32 MiB of them, to a server whose maxBody has it hold the whole body before the route reads it 64 KiB at a time: each run is searched as
    # far as it goes, not to the part's end, which made this 4.6 s of a server built with --release.
    {
        printf -- '--%s\r\nContent-Disposition: form-data; name="f"; filename="like"\r\n\r\n' "$B"
        python3 -I -c 'import sys; sys.stdout.buffer.write(b"\r\n--XyZq" * 4194304)'
        printf -- '\r\n--%s--\r\n' "$B"
    } >"$work/held"
    request /count "$TYPE" "$work/held"
    rm -f "$work/held"
    if [ -r "/proc/$pid/stat" ]; then
        spent=$(cpu)
        is "32 MiB of them held in memory is read a run at a time" $'200\nf 33554432 pieces' "$(sent whole "$held")"
        spent=$(($(cpu) - spent))
        check "in time that grows with its size: $spent hundredths of a second of the server's" [ "$spent" -lt 150 ]
    else
        is "32 MiB of them held in memory is read a run at a time" $'200\nf 33554432 pieces' "$(sent whole "$held")"
    fi
    rm -f "$work/request"
    # A run is searched only as far as what's there: here, read as it arrives, the route starts reading when 64 KiB and two bytes of the part have come in
    # one go, the last four the start of the boundary, and the rest of it hasn't. 64 KiB can't go out, as the boundary starts inside it; what's sure goes,
    # and the rest waits for more. A search that ran on past what's there would look at whatever the buffer held before, and give out the boundary's start.
    {
        printf -- '--%s\r\nContent-Disposition: form-data; name="f"; filename="f"\r\n\r\n' "$B"
        head -c 65534 /dev/zero | tr '\0' x
        printf -- '\r\n--%s--\r\n' "$B"
    } >"$work/body"
    request /late "$TYPE" "$work/body"
    is "a boundary that starts inside the 64 KiB a read gives out, not all of it there yet" $'200\nf 65534 pieces' "$(sent cut "$stream" $((65 + 65534 + 4)))" # the part's head is 65 bytes
    is "a body that keeps coming as fast as it's read still has only its route's time" $'408\n{"type":"about:blank","title":"Request Timeout","status":408,"code":"upload_timed_out"}' "$(python3 -I tests/multipart/send.py flood "$port" /slowly "$B")"
    nothing_left "those"

    # A form as a browser sends it, byte for byte.
    local W=----WebKitFormBoundary7MA4YWxkTrZu0gW
    printf -- '--%s\r\nContent-Disposition: form-data; name="title"\r\n\r\nHolidays, 2026\r\n--%s\r\nContent-Disposition: form-data; name="note"\r\n\r\nline one\r\nline two\r\n--%s\r\nContent-Disposition: form-data; name="photo"; filename="b\xc3\xa5t.png"\r\nContent-Type: image/png\r\n\r\n\x89PNG\r\n\x1a\n\0\0\r\n--%s\r\nContent-Disposition: form-data; name="none"; filename=""\r\nContent-Type: application/octet-stream\r\n\r\n\r\n--%s--\r\n' "$W" "$W" "$W" "$W" "$W" >"$work/body"
    request /parts "multipart/form-data; boundary=$W" "$work/body"
    want=$'200\n"title" - - 14 "Holidays, 2026"\n"note" - - 18 "line one\\r\\nline two"\n"photo" "båt.png" "image/png" 10 "\xef\xbf\xbdPNG\\r\\n\\u001a\\n\\u0000\\u0000"\n"none" "" "application/octet-stream" 0 ""'
    is "a browser's form" "$want" "$(sent whole "$port")"
    is "and read as it arrives" "$want" "$(sent whole "$stream")"
    is "and a byte at a time" "$want" "$(sent bytes "$stream")"
    local cuts=$(($(wc -c <"$work/body") - 1))
    is "and cut in two at each of its bytes" "$cuts cuts"$'\n'"$want" "$(sent cuts "$stream")"
    is "and the same when the server has read it first" "$cuts cuts"$'\n'"$want" "$(sent cuts "$port")"
    is "twice on one connection" "$want"$'\n'"$want" "$(sent twice "$port")"
    is "and when the route read each of them" "$want"$'\n'"$want" "$(sent twice "$stream")"
    is "and both sent before either is answered" "$want"$'\n'"$want" "$(sent pipelined "$stream")"

    # What RFC 7578 and RFC 2046 say a body can be.
    local good=$'200\n"a" - - 1 "1"'
    parts "the least there can be" "$TYPE" "$(one 'name="a"' 1)$END" "$good"
    parts "no line break after the last boundary" "$TYPE" "$(one 'name="a"' 1)--$B--" "$good"
    parts "text before the first boundary and after the last" "$TYPE" "nobody reads this\\r\\n$(one 'name="a"' 1)$END--$B\\r\\nor this\\r\\n--$B--\\r\\n" "$good"
    parts "a first line that only starts like a boundary" "$TYPE" "--${B}x\\r\\n$(one 'name="a"' 1)$END" "$good"
    parts "spaces after a boundary" "$TYPE" "--$B \\t \\r\\nContent-Disposition: form-data; name=\"a\"\\r\\n\\r\\n1\\r\\n--$B-- \\t" "$good"
    parts "a boundary in quotes" "multipart/form-data; boundary=\"$B\"" "$(one 'name="a"' 1)$END" "$good"
    parts "after another parameter, in any case" "Multipart/Form-Data; charset=utf-8; BOUNDARY=$B;" "$(one 'name="a"' 1)$END" "$good"
    local longest=0123456789012345678901234567890123456789012345678901234567890123456789
    parts "a boundary of 70 characters" "multipart/form-data; boundary=$longest" "--$longest\\r\\nContent-Disposition: form-data; name=\"a\"\\r\\n\\r\\n1\\r\\n--$longest--" "$good"
    parts "content that looks like a boundary and isn't" "$TYPE" "$(one 'name="a"' "a\\r\\n--${B}x\\r\\n--\\r\\nb --$B c\\r\\n-")$END" $'200\n"a" - - 27 "a\\r\\n--XyZx\\r\\n--\\r\\nb --XyZ c\\r\\n-"'
    parts "bytes that aren't text" "$TYPE" "$(one 'name="f"; filename="b.bin"' 'a\0000b\0377c')$END" $'200\n"f" "b.bin" - 5 "a\\u0000b\xef\xbf\xbdc"'
    parts "an empty part" "$TYPE" "$(one 'name="a"' '')$END" $'200\n"a" - - 0 ""'
    parts "no parts" "$TYPE" "$END" "200"
    parts "other headers on a part, and names in any case" "$TYPE" "--$B\\r\\nX-Other: 1\\r\\ncontent-type:  text/plain \\r\\nCONTENT-DISPOSITION: FORM-DATA; NAME=\"a\"; FileName=\"x.txt\"\\r\\nContent-Type: text/second\\r\\n\\r\\n1\\r\\n$END" $'200\n"a" "x.txt" "text/plain" 1 "1"'
    parts "a name with no quotes" "$TYPE" "$(one 'name=a; filename=x.txt' 1)$END" $'200\n"a" "x.txt" - 1 "1"'
    parts "a quote and a semicolon in a name" "$TYPE" "$(one 'name="a\\"b;c"; filename="x;y\\\\z.txt"' 1)$END" $'200\n"a\\"b;c" "z.txt" - 1 "1"'
    parts "a \`filename*\` is passed over, as RFC 7578 says" "$TYPE" "$(one "name=\"a\"; filename*=UTF-8''x.txt; filename=\"plain.txt\"" 1)$(one "name=\"b\"; filename*=UTF-8''x.txt" 2)$END" $'200\n"a" "plain.txt" - 1 "1"\n"b" - - 1 "2"'
    parts "a \`_charset_\` field is passed over" "$TYPE" "$(one 'name="_charset_"' iso-8859-1)$(one 'name="a"' 1)$END" "$good"
    parts "text that isn't UTF-8 is mended" "$TYPE" "$(one 'name="a\0351"' 'caf\0351')$END" $'200\n"a\xef\xbf\xbd" - - 6 "caf\xef\xbf\xbd"'

    # A client's name for a file, which is never a path.
    parts "a Windows path" "$TYPE" "$(one 'name="f"; filename="C:\\\\Users\\\\me\\\\cv.doc"' 1)$END" $'200\n"f" "cv.doc" - 1 "1"'
    parts "a path that climbs" "$TYPE" "$(one 'name="f"; filename="../../../etc/cron.d/x"' 1)$END" $'200\n"f" "x" - 1 "1"'
    parts "a name that's the directory above" "$TYPE" "$(one 'name="f"; filename=".."' 1)$(one 'name="g"; filename="a/.."' 1)$(one 'name="h"; filename="."' 1)$END" $'200\n"f" "" - 1 "1"\n"g" "" - 1 "1"\n"h" "" - 1 "1"'
    parts "a name that ends in a slash" "$TYPE" "$(one 'name="f"; filename="dir/"' 1)$END" $'200\n"f" "" - 1 "1"'
    parts "a name that's dots and spaces" "$TYPE" "$(one 'name="f"; filename=".. "' 1)$(one 'name="g"; filename="..."' 1)$(one 'name="h"; filename="a/. . ."' 1)$END" $'200\n"f" "" - 1 "1"\n"g" "" - 1 "1"\n"h" "" - 1 "1"'
    parts "dots and spaces at a name's end" "$TYPE" "$(one 'name="f"; filename="a.txt. ."' 1)$(one 'name="g"; filename=".profile"' 1)$END" $'200\n"f" "a.txt" - 1 "1"\n"g" ".profile" - 1 "1"'
    parts "control characters past ASCII, and ones that turn text round" "$TYPE" "$(one 'name="f"; filename="a\0302\0205b\0302\0233c.txt"' 1)$(one 'name="g"; filename="evil\0342\0200\0256txt.exe"' 1)$(one 'name="h"; filename="\0342\0201\0246x\0357\0273\0277y\0342\0200\0213"' 1)$END" $'200\n"f" "abc.txt" - 1 "1"\n"g" "eviltxt.exe" - 1 "1"\n"h" "xy" - 1 "1"'
    parts "a tab in a name" "$TYPE" "$(one 'name="f"; filename="a\tb.txt"' 1)$END" $'200\n"f" "ab.txt" - 1 "1"'
    parts "a control character in a name" "$TYPE" "$(one 'name="f"; filename="a\0001b.txt"' 1)$END" "$(malformed 'a part has a header with a control character in it')"
    parts "a NUL in a name" "$TYPE" "$(one 'name="f"; filename="a.php\0000.txt"' 1)$END" "$(malformed 'a part has a header with a control character in it')"

    # What isn't one.
    parts "a body with nothing in it" "$TYPE" "" "$(malformed 'the body has no boundary in it')"
    parts "a body with no boundary in it" "$TYPE" "name=a&value=1" "$(malformed 'the body has no boundary in it')"
    parts "line ends that aren't CRLF" "$TYPE" "--$B\\nContent-Disposition: form-data; name=\"a\"\\n\\n1\\n--$B--\\n" "$(malformed 'the body has no boundary in it')"
    parts "no closing boundary" "$TYPE" "$(one 'name="a"' 1)" "$(malformed 'the body ends before its closing boundary')"
    parts "a closing boundary cut short" "$TYPE" "$(one 'name="a"' 1)--$B-" "$(malformed 'the body ends before its closing boundary')"
    parts "an end inside a part" "$TYPE" "--$B\\r\\nContent-Disposition: form-data; name=\"a\"\\r\\n\\r\\n1" "$(malformed 'the body ends before its closing boundary')"
    parts "an end inside a part's headers" "$TYPE" "--$B\\r\\nContent-Disposition: form-data; name=\"a\"\\r\\n" "$(malformed "the body ends inside a part's headers")"
    parts "an end after a boundary" "$TYPE" "--$B\\r\\n" "$(malformed "the body ends inside a part's headers")"
    parts "a part with no headers" "$TYPE" "--$B\\r\\n\\r\\n1\\r\\n$END" "$(malformed 'a part has no `Content-Disposition` with a `name`')"
    parts "a part with no Content-Disposition" "$TYPE" "--$B\\r\\nContent-Type: text/plain\\r\\n\\r\\n1\\r\\n$END" "$(malformed 'a part has no `Content-Disposition` with a `name`')"
    parts "a part with no name" "$TYPE" "$(one 'filename="x.txt"' 1)$END" "$(malformed 'a part has no `Content-Disposition` with a `name`')"
    parts "a part that isn't form-data" "$TYPE" "--$B\\r\\nContent-Disposition: attachment; name=\"a\"\\r\\n\\r\\n1\\r\\n$END" "$(malformed "a part's \`Content-Disposition\` isn't \`form-data\`")"
    parts "two Content-Dispositions" "$TYPE" "--$B\\r\\nContent-Disposition: form-data; name=\"a\"\\r\\nContent-Disposition: form-data; name=\"b\"\\r\\n\\r\\n1\\r\\n$END" "$(malformed 'a part has two `Content-Disposition` headers')"
    parts "two names" "$TYPE" "$(one 'name="a"; name="b"' 1)$END" "$(malformed "a part's \`Content-Disposition\` has two names")"
    parts "two file names" "$TYPE" "$(one 'name="a"; filename="safe.txt"; filename="evil.php"' 1)$END" "$(malformed "a part's \`Content-Disposition\` has two file names")"
    parts "a quote that's never closed" "$TYPE" "$(one 'name="a' 1)$END" "$(malformed "a part's \`Content-Disposition\` can't be read")"
    parts "a parameter with no value" "$TYPE" "$(one 'name="a"; filename' 1)$END" "$(malformed "a part's \`Content-Disposition\` can't be read")"
    parts "something after a quoted value" "$TYPE" "$(one 'name="a"x' 1)$END" "$(malformed "a part's \`Content-Disposition\` can't be read")"
    parts "a header line with no colon" "$TYPE" "--$B\\r\\nContent-Disposition form-data\\r\\n\\r\\n1\\r\\n$END" "$(malformed 'a part has a header line with no name')"
    parts "a header line with no name" "$TYPE" "--$B\\r\\n: form-data; name=\"a\"\\r\\n\\r\\n1\\r\\n$END" "$(malformed 'a part has a header line with no name')"
    parts "a line break inside a header" "$TYPE" "--$B\\r\\nContent-Disposition: form-data;\\n name=\"a\"\\r\\n\\r\\n1\\r\\n$END" "$(malformed 'a part has a header with a control character in it')"
    parts "something after a boundary" "$TYPE" "--$B-x\\r\\n$(one 'name="a"' 1)$END" "$(malformed "a boundary's line has something after the boundary")"
    parts "something after a boundary's spaces" "$TYPE" "$(one 'name="a"' 1)--$B  x\\r\\n$END" "$(malformed "a boundary's line has something after the boundary")"
    parts "a boundary with too many spaces after it" "$TYPE" "--$B$(printf '%70s' '')\\r\\n$(one 'name="a"' 1)$END" "$(malformed "a boundary's line has more than 64 spaces after it")"
    local none='its `Content-Type` has no `boundary` of 1 to 70 characters'
    parts "no boundary in the Content-Type" "multipart/form-data" "$(one 'name="a"' 1)$END" "$(malformed "$none")"
    parts "an empty one" "multipart/form-data; boundary=" "$(one 'name="a"' 1)$END" "$(malformed "$none")"
    parts "an empty one in quotes" 'multipart/form-data; boundary=""' "$(one 'name="a"' 1)$END" "$(malformed "$none")"
    parts "one of 71 characters" "multipart/form-data; boundary=${longest}1" "--${longest}1\\r\\nContent-Disposition: form-data; name=\"a\"\\r\\n\\r\\n1\\r\\n--${longest}1--" "$(malformed "$none")"
    parts "one with a space in it" 'multipart/form-data; boundary="a b"' "--a b\\r\\nContent-Disposition: form-data; name=\"a\"\\r\\n\\r\\n1\\r\\n--a b--" "$(malformed "$none")"
    parts "two of them" "multipart/form-data; boundary=$B; boundary=other" "$(one 'name="a"' 1)$END" "$(malformed "$none")"
    parts "one that's never closed" "multipart/form-data; boundary=\"$B" "$(one 'name="a"' 1)$END" "$(malformed "$none")"
    parts "a form that isn't multipart" "application/x-www-form-urlencoded" "a=1" "$NOT_MULTIPART"
    parts "another kind of multipart" "multipart/mixed; boundary=$B" "$(one 'name="a"' 1)$END" "$NOT_MULTIPART"
    parts "a type that only starts like it" "multipart/form-database; boundary=$B" "$(one 'name="a"' 1)$END" "$NOT_MULTIPART"
    parts "no Content-Type at all" "" "$(one 'name="a"' 1)$END" "$NOT_MULTIPART"
    nothing_left "all of those"
    is "a body that's malformed is the last on a connection its route was reading from" "$(malformed 'the body has no boundary in it')"$'\nclosed' "$(body 'no boundary here'; request /parts "$TYPE" "$work/body"; sent twice "$stream")"
    is "and not on one where it had all arrived" "$(malformed 'the body has no boundary in it')"$'\n'"$(malformed 'the body has no boundary in it')" "$(sent twice "$port")"

    # Each limit, with 600 for the body, 40 for a file, 10 for a field, 3 parts and 120 for a part's headers.
    local head pad three
    limit() { parts "$1" "$TYPE" "$2" "$3" /limits; }
    limit "a field of 10 bytes" "$(one 'name="a"' 0123456789)$END" $'200\n"a" - - 10 "0123456789"'
    limit "a field of 11" "$(one 'name="a"' 01234567890)$END" "$(too_large maxField 10)"
    limit "a file of 40 bytes" "$(one 'name="a"; filename="f"' 0123456789012345678901234567890123456789)$END" $'200\n"a" "f" - 40 "0123456789012345678901234567890123456789"'
    limit "a file of 41" "$(one 'name="a"; filename="f"' 01234567890123456789012345678901234567890)$END" "$(too_large maxFile 40)"
    three="$(one 'name="a"' 1)$(one 'name="b"' 2)$(one 'name="c"' 3)"
    limit "three parts" "$three$END" $'200\n"a" - - 1 "1"\n"b" - - 1 "2"\n"c" - - 1 "3"'
    limit "four parts" "$three$(one 'name="d"' 4)$END" "$(too_large maxParts 3)"
    head='Content-Disposition: form-data; name="a"\r\nX-Pad: '
    pad=$(printf '%*s' $((120 - 4 - $(printf '%b' "$head" | wc -c))) '' | tr ' ' p)
    limit "a part with 120 bytes of headers" "--$B\\r\\n$head$pad\\r\\n\\r\\n1\\r\\n$END" "$good"
    limit "a part with 121" "--$B\\r\\n$head${pad}p\\r\\n\\r\\n1\\r\\n$END" "$(too_large maxPartHead 120)"
    limit "a part whose headers never end" "--$B\\r\\n$head$pad$pad$pad" "$(too_large maxPartHead 120)"
    body "$(one 'name="a"' 1)$END"
    pad=$(printf '%*s' $((600 - $(wc -c <"$work/body"))) '' | tr ' ' e)
    limit "a body of 600 bytes" "$(one 'name="a"' 1)$END$pad" "$good"
    limit "a body of 601" "$(one 'name="a"' 1)$END${pad}e" "$(too_large maxTotal 600)"
    body "$(one 'name="a"; filename="f"' 01234567890123456789012345678901234567890)$END"
    request /small-save "$TYPE" "$work/body"
    is "a file over its limit isn't saved" "$(too_large maxFile 40)" "$(sent whole "$stream")"
    nothing_left "a file went over its limit"
    is "nor when it had all arrived" "$(too_large maxFile 40)" "$(sent whole "$port")"
    nothing_left "that"

    # Clients that don't finish.
    printf -- '--%s\r\nContent-Disposition: form-data; name="one"; filename="one"\r\n\r\n' "$B" >"$work/two"
    head -c 100000 /dev/zero >>"$work/two"
    printf -- '\r\n--%s\r\nContent-Disposition: form-data; name="two"; filename="two"\r\n\r\n' "$B" >>"$work/two"
    head -c 400000 /dev/zero >>"$work/two"
    printf -- '\r\n--%s--\r\n' "$B" >>"$work/two"
    request /drop "$TYPE" "$work/two"
    sent stop "$port" 300000
    nothing_left "a client hung up in the middle of its second file"
    sent stop "$port" 50000
    nothing_left "a client hung up in the middle of its first"
    request /slowly "$TYPE" "$work/two"
    is "a body that takes longer than its route allows" $'408\n{"type":"about:blank","title":"Request Timeout","status":408,"code":"upload_timed_out"}' "$(sent hold "$port" 300000)"
    request /count "$TYPE" "$work/two"
    is "and one with a piece that takes longer than the server's readTimeout" $'408\n{"type":"about:blank","title":"Request Timeout","status":408,"code":"upload_timed_out"}' "$(sent hold "$port" 300000)"
    request /first "$TYPE" "$work/two"
    is "a handler that stops reading is answered, and that's the last on its connection" $'200\none\nclosed' "$(sent twice "$port")"
    nothing_left "those"

    "${CURL[@]}" -o /dev/null -F "one=@$work/b.bin" "$url/wait" 2>/dev/null &
    local waiting=$!
    for _ in $(seq 1 500); do
        [ "$("${CURL[@]}" "$url/waiting")" = 1 ] && break
        sleep 0.01
    done
    is "a handler that's still running" 1 "$("${CURL[@]}" "$url/waiting")"
    is "has its file, in its directory" 2 "$(left)"
    kill -KILL "$waiting"
    wait "$waiting" 2>/dev/null
    for _ in $(seq 1 500); do
        [ "$("${CURL[@]}" "$url/waiting")" = 0 ] && break
        sleep 0.01
    done
    is "and hears through \`req.gone\` that its client went" 0 "$("${CURL[@]}" "$url/waiting")"
    nothing_left "a client went while its handler waited"

    # Typed routes.
    local photos="http://127.0.0.1:$typed/photos"
    strip() { sed 's/"photoAt":"[^"]*",//'; }
    got=$("${CURL[@]}" -F title=Cat -F stars=5 -F tags=a -F tags=b -F note=hi -F "photo=@$work/a.txt;type=text/plain" -F "spare=@$work/b.bin" -F "extras=@$work/a.txt" -F "extras=@$work/b.bin" -F "unasked=@$work/b.bin" -F other=x "$photos")
    is "a typed route reads a record from the parts" '{"title":"Cat","stars":5,"tags":["a","b"],"note":"hi","photo":"a.txt","photoType":"text/plain","photoSize":13,"spare":300000,"extras":[13,300000]}' "$(echo "$got" | strip)"
    case $got in
    *"\"photoAt\":\"$work/tmp/sloppy-upload-"*) pass "with its files saved where the route says" ;;
    *) fail "with its files saved where the route says: $got" ;;
    esac
    nothing_left "a typed route returned"
    got=$("${CURL[@]}" -F title=Cat -F stars=5 -F tags=a -F "photo=@$work/a.txt" "$photos" | strip)
    is "one value for a list, and what's optional left out" '{"title":"Cat","stars":5,"tags":["a"],"note":null,"photo":"a.txt","photoType":"text/plain","photoSize":13,"spare":null,"extras":[]}' "$got"
    got=$("${CURL[@]}" -F title=Cat -F stars=5 -F "photo=@$work/a.txt" "$photos" | strip)
    is "and no value for one" '{"title":"Cat","stars":5,"tags":[],"note":null,"photo":"a.txt","photoType":"text/plain","photoSize":13,"spare":null,"extras":[]}' "$got"
    body "$(one 'name="title"' Cat)$(one 'name="stars"' 5)--$B\\r\\nContent-Disposition: form-data; name=\"photo\"; filename=\"p.txt\"\\r\\n\\r\\nabc\\r\\n--$B\\r\\nContent-Disposition: form-data; name=\"spare\"; filename=\"\"\\r\\nContent-Type: application/octet-stream\\r\\n\\r\\n\\r\\n$END"
    request /photos "$TYPE" "$work/body"
    is "a file input with nothing chosen is no file" $'200\n{"title":"Cat","stars":5,"tags":[],"note":null,"photo":"p.txt","photoType":"application/octet-stream","photoSize":3,"spare":null,"extras":[]}' "$(sent whole "$typed" | strip)"
    got=$("${CURL[@]}" -F title=Cat -F stars=many -F "photo=@$work/a.txt" "$photos")
    is "a field of the wrong type" '{"type":"about:blank","title":"Bad Request","status":400,"code":"invalid_request","problems":[{"fields":["stars"],"code":"wrong_type","message":"this has to be a whole number, and it'"'"'s text","in":"body"}]}' "$got"
    got=$("${CURL[@]}" -F title=Cat -F stars=5 "$photos")
    case $got in
    *'"status":400,"code":"invalid_request"'*'"fields":["photo"],"code":"missing"'*) pass "a file that's missing" ;;
    *) fail "a file that's missing: $got" ;;
    esac
    got=$("${CURL[@]}" -F title=Cat -F stars=5 -F photo=text "$photos")
    case $got in
    *'"status":400,"code":"invalid_request"'*'"fields":["photo"]'*) pass "text where a file is wanted" ;;
    *) fail "text where a file is wanted: $got" ;;
    esac
    is "two files where one is wanted" 400 "$("${CURL[@]}" -o /dev/null -w '%{http_code}' -F title=Cat -F stars=5 -F "photo=@$work/a.txt" -F "photo=@$work/a.txt" "$photos")"
    nothing_left "a typed route refused what it read"
    got=$("${CURL[@]}" -o "$work/answer" -w '%{http_code} %{size_upload}' -H 'X-Deny: 1' -F title=Cat -F stars=5 -F "photo=@$work/c.bin" "$photos")
    is "a guard comes before the body" '401 {"type":"about:blank","title":"Unauthorized","status":401,"code":"denied"}' "${got%% *} $(cat "$work/answer")"
    check "which is never sent by a client that asks first: ${got##* } bytes" [ "${got##* }" -lt 10000 ]
    nothing_left "a guard refused"
    is "a body that isn't a form" '{"type":"about:blank","title":"Unsupported Media Type","status":415,"code":"not_multipart"}' "$("${CURL[@]}" -H 'Content-Type: application/json' -d '{"title":"Cat"}' "$photos")"
    head -c 34000000 /dev/zero >"$work/zeros"
    is "a file over the route's limit" '{"type":"about:blank","title":"Content Too Large","status":413,"code":"upload_too_large","limit":"maxFile","max":33554432}' "$("${CURL[@]}" -F title=Cat -F stars=5 -F "photo=@$work/zeros" "$photos")"
    nothing_left "a typed route's file was too big"
    rm -f "$work/zeros"
    got=$("${CURL[@]}" -F title=Cat -F stars=5 -F "photo=@$work/b.bin" "$photos?keep=$work/kept" | strip)
    is "a file the handler moved" '{"title":"Cat","stars":5,"tags":[],"note":null,"photo":"b.bin","photoType":"application/octet-stream","photoSize":300000,"spare":null,"extras":[]}' "$got"
    check "is where it was moved to" cmp -s "$work/b.bin" "$work/kept/photo"
    nothing_left "a typed route's file was moved"
    is "a JSON route beside it is as it was" '{"keep":"x"}' "$("${CURL[@]}" -H 'Content-Type: application/json' -d '{"keep":"x"}' "http://127.0.0.1:$typed/json")"
    got=$("${CURL[@]}" "http://127.0.0.1:$typed/openapi.json" | python3 -I -c '
import json, sys
doc = json.load(sys.stdin)
post = doc["paths"]["/photos"]["post"]
schemas = doc["components"]["schemas"]
photo = schemas["Photo"]["properties"]
print(sorted(post["requestBody"]["content"]), post["requestBody"]["content"]["multipart/form-data"]["schema"])
print(photo["photo"], photo["extras"], photo["title"], sorted(schemas["Photo"]["required"]))
print({k: v for k, v in schemas["Upload"].items() if k != "description"}, sorted(post["responses"]))
print(sorted(doc["paths"]["/json"]["post"]["requestBody"]["content"]))')
    is "the document says it's a form, with files as binary" "['multipart/form-data'] {'\$ref': '#/components/schemas/Photo'}
{'\$ref': '#/components/schemas/Upload'} {'type': 'array', 'items': {'\$ref': '#/components/schemas/Upload'}} {'type': 'string'} ['extras', 'photo', 'stars', 'tags', 'title']
{'type': 'string', 'format': 'binary'} ['200', '400', '401', '408', '413', '415', '500']
['application/json']" "$got"

    # `fetch`, sending.
    head -c 20000000 /dev/urandom >"$work/big.bin"
    printf 'a small file\nof two lines\n' >"$work/small.txt"
    rm -f "$work"/kept/*
    "$work/client${3:-}" "$url" "$work/small.txt" "$work/big.bin" "$work/kept" >"$work/client.out" 2>"$work/client.err"
    is "fetch's client ends well" 0 $?
    is "with nothing on standard error" "" "$(cat "$work/client.err")"
    grep -v '^ok \|^reused$' "$work/client.out" | while read -r line; do fail "fetch: $line"; done
    is "fetch sends forms: every check passed" 23 "$(grep -c '^ok ' "$work/client.out")"
    is "and kept its connection for each of the five" 5 "$(grep -c '^reused$' "$work/client.out")"
    check "none of them failed" [ "$(grep -c '^FAILED' "$work/client.out")" = 0 ]
    # And what it sends, as Python's own parser reads it.
    rm -f "$work/other-port"
    python3 -I tests/multipart/receive.py "$work/other-port" &
    local other=$!
    for _ in $(seq 1 500); do
        [ -s "$work/other-port" ] && break
        sleep 0.01
    done
    got=$(MULTIPART_OTHER="http://127.0.0.1:$(cat "$work/other-port")/" "$work/client${3:-}" "$url" "$work/small.txt" "$work/big.bin" "$work/kept" 2>&1)
    wait "$other"
    md5() { md5sum "$1" | cut -d' ' -f1; }
    is "what fetch sends is what Python's parser reads" "200 title|None|None|14|$(printf 'Bl\xc3\xa5b\xc3\xa6r "jam"' | md5sum | cut -d' ' -f1)
big|big.bin|application/x-big|20000000|$(md5 "$work/big.bin")
empty|None|None|0|d41d8cd98f00b204e9800998ecf8427e
small|sm all.txt|text/plain|26|$(md5 "$work/small.txt")" "$got"
    rm -f "$work"/kept/* "$work/big.bin"
    nothing_left "fetch's uploads"

    if [ "$build" = release ] && [ -r "/proc/$pid/status" ]; then
        # Files far bigger than anything that's held. Holes, so they cost no disk here, and what the server writes is removed as soon as it's been looked at.
        hwm() { awk '/^VmHWM:/ { print $2 }' "/proc/$pid/status"; }
        local before after
        request /parts "$TYPE" "$work/like"
        before=$(hwm)
        sent whole "$port" >"$work/answer"
        after=$(hwm)
        is "2 MB of lines that start like a boundary, held in memory" 200 "$(head -1 "$work/answer")"
        check "takes the memory any 2 MB would: $before kB before and $after kB at most since" [ $((after - before)) -lt 16384 ]
        truncate -s 300M "$work/sparse"
        before=$(hwm)
        got=$("${CURL[@]}" -F "one=@$work/sparse" "$url/save" | cut -d' ' -f2-)
        is "300 MiB is saved" '314572800 "sparse"' "$got"
        check "and it's all there" cmp -s "$work/sparse" "$work/kept/0"
        rm -f "$work/kept/0"
        after=$(hwm)
        check "with the server's memory where it was: $before kB before and $after kB at most since" [ $((after - before)) -lt 4096 ]
        "$work/client-release" "$url" "$work/small.txt" "$work/sparse" "$work/kept" "$work/sparse" >"$work/client.out" 2>&1
        is "fetch sends 300 MiB from a path" "ok a very big file from a path" "$(grep -v '^peak' "$work/client.out")"
        local peak
        peak=$(sed -n 's/^peak //p' "$work/client.out")
        check "without ever holding it: $peak kB at most" [ "${peak:-999999}" -lt 20000 ]
        truncate -s 2100M "$work/sparse"
        got=$("${CURL[@]}" -F "one=@$work/sparse" "$url/count")
        is "2100 MiB goes through a server whose maxBody is 64 KiB" 'one 2202009600 pieces' "$got"
        check "with its memory still where it was: $(hwm) kB at most" [ $(($(hwm) - before)) -lt 4096 ]
        is "and is still a 413 to any other route" 413 "$("${CURL[@]}" -o /dev/null -w '%{http_code}' -F "one=@$work/sparse" "$url/plain")"
        truncate -s 300M "$work/sparse"
        before=$(hwm)
        is "300 MiB over TLS" 'one 314572800 pieces' "$("${CURL[@]}" --cacert "$work/cert.pem" -F "one=@$work/sparse" "https://localhost:$tls/count")"
        after=$(hwm)
        check "with what a connection over TLS takes and no more: $before kB before and $after kB at most since" [ $((after - before)) -lt 4096 ]
        rm -f "$work/sparse"
        nothing_left "the big ones"
    fi

    # Stopping, with an upload in the middle of its second file: the request is cancelled, and what it saved goes with it.
    request /drop "$TYPE" "$work/two"
    sent hold "$port" 300000 >"$work/held" 2>&1 &
    local held=$!
    for _ in $(seq 1 500); do
        [ "$(left)" = 3 ] && break
        sleep 0.01
    done
    is "an upload that's under way has a directory, its first file and the start of its second" 3 "$(left)"
    is "the server is asked to stop" stopping "$("${CURL[@]}" "$url/stop")"
    wait "$pid"
    is "$build: it stops cleanly, with nothing leaked" 0 $?
    pid=
    wait "$held" 2>/dev/null
    is "and nothing is left where files are saved" 0 "$(left)"
    is "with nothing on standard error but the panic it was asked for" "" "$(grep -v 'after saving' "$work/err")"
    is "which it said twice" 2 "$(grep -c 'after saving' "$work/err")"
}

# Uploads that share a connection over HTTP/2, against a server that counts what it's sent against the window it gave.
h2_windows() { # which build these are of, and the client
    python3 -I tests/multipart/h2check.py "$work/cert.pem" "$work/key.pem" >"$work/h2.out" 2>/dev/null &
    local checker=$! h2port= got
    for _ in $(seq 1 500); do
        h2port=$(sed -n 's/^port //p' "$work/h2.out")
        [ -n "$h2port" ] && break
        sleep 0.01
    done
    head -c 600000 /dev/zero | tr '\0' z >"$work/h2.bin"
    got=$("$2" "https://localhost:$h2port/up" "$work/cert.pem" "$work/h2.bin" 4 2>&1)
    is "$1: four files at once over HTTP/2 are all answered" $'first: 200 ok\nupload 0: 200 ok\nupload 1: 200 ok\nupload 2: 200 ok\nupload 3: 200 ok' "$got"
    for _ in $(seq 1 500); do
        grep -q streams "$work/h2.out" && break
        sleep 0.01
    done
    kill "$checker" 2>/dev/null
    wait "$checker" 2>/dev/null
    is "and nothing was sent past the connection's window" "5 streams, lowest window 0 or more, 0 frames past it" "$(grep streams "$work/h2.out" | sed 's/, [0-9]* bytes of DATA//')"
}

# A part's path is text, so a `TMPDIR` that isn't UTF-8 isn't where it's saved.
mkdir -p "$work/fine-tmp" "$work/bad-tmp"$'\377'
is "with a TMPDIR that isn't UTF-8, a part isn't saved there" "not saved: upload_not_saved" "$(TMPDIR="$work/bad-tmp"$'\377' "$work/tmpdir" 2>"$work/tmpdir.err")"
check "and standard error says why" grep -q "isn't UTF-8" "$work/tmpdir.err"
is "and with one that is, it's saved, at a path that's text, as JSON too" "saved true true" "$(TMPDIR="$work/fine-tmp" "$work/tmpdir" 2>/dev/null)"
is "with no connection: routes that would hide an upload route are refused, and 20,000 mangled bodies are answered" "$(sed -n 's|.*// expect: ||p' tests/run/http_upload.slop)" "$("$work/http_upload" 2>/dev/null)"
h2_windows sanitized "$work/h2client"
[ -n "${SLOPPY_MULTIPART_ONE_RUN:-}" ] || h2_windows release "$work/h2client-release"
checks sanitized "$work/server"
# A mutation run only needs one of them.
[ -n "${SLOPPY_MULTIPART_ONE_RUN:-}" ] || checks release "$work/server-release" -release
finish_tests
