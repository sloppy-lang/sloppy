#!/usr/bin/env bash
# `xml.shape`, and XML over `http`: the tests in tests/xml/shape.slop, what shape_tool.slop makes of documents that are cut, flipped and spliced, and a
# 30 MB listing read a record at a time in little memory. All of it under ASan and UBSan with leak checking, and then with --release, whose free lists ASan
# bypasses. Then what `sloppy check` says of a path or a format that can't be, and tests/xml/server.slop from outside, with curl, for each `Accept` and
# `Content-Type` and a date in a format, and the OpenAPI document it gives, which is openapi.expect. SLOPPY_XML_FUZZ says how many documents to fuzz with
# under the sanitizers, and --release gets twenty times that.
#
#   tests/xml/shape.sh --speed    also times reading 30 MB into records, beside the same as a tree. It checks nothing, as the answer depends on what else is running.
#
# For tests/mutate.sh, with what this checks. Building the compiler each time is most of what each one takes:
#   tests/mutate.sh --timeout 600 tests/xml/shape_mutants.tsv -- bash -c 'mkdir -p build && sql/deps.sh && odin build src -out:build/sloppy -debug && kit/build.sh && tests/xml/shape.sh'
set -u
guard_seconds=900
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
work=$PWD/build/xml_shape
rm -rf "$work"
mkdir -p "$work"
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$PWD/build/xdg}
export SLOPPY_CHECK_LEAKS=1

test_area="xml shapes"
# A shape that can't be made panics, which the tests catch, so that one line is theirs.
clean() { ! grep -v 'panic: xml.shape for' "$1" | grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked \|panic'; }
docs="tests/xml/docs/s3.xml tests/xml/docs/atom.xml tests/xml/docs/soap-fault.xml tests/xml/docs/drawing.svg"

fuzz=${SLOPPY_XML_FUZZ:-3000}
for flavour in ${SLOPPY_XML_FLAVOURS:---sanitize --release}; do
    build/sloppy test "$flavour" tests/xml/shape.slop >"$work/out" 2>&1
    code=$?
    if [ "$code" -eq 0 ] && grep -q ', 0 failed' "$work/out" && clean "$work/out"; then
        pass "$flavour: $(tail -1 "$work/out")"
    else
        fail "$flavour: exit code $code"
        grep -v '^ok ' "$work/out" | sed 's/^/  | /' | tail -40
    fi

    build/sloppy build "$flavour" -o "$work/tool" tests/xml/shape_tool.slop || exit 1
    [ "$flavour" = --release ] && fuzz=$((fuzz * 20))
    # shellcheck disable=SC2086
    timeout -k 5 600 "$work/tool" fuzz "$fuzz" 1 $docs >"$work/fuzzed" 2>&1
    code=$?
    if [ "$code" -eq 0 ] && clean "$work/fuzzed"; then
        pass "$flavour: $(tail -1 "$work/fuzzed")"
    else
        fail "$flavour: fuzzing, with exit code $code"
        tail -30 "$work/fuzzed" | cut -c1-2000
    fi
done

# A `Decimal` is only in a program that imports it, so it has one of its own.
build/sloppy test --sanitize tests/xml/decimal.slop >"$work/out" 2>&1
code=$?
if [ "$code" -eq 0 ] && grep -q ', 0 failed' "$work/out" && clean "$work/out"; then
    pass "a Decimal: $(tail -1 "$work/out")"
else
    fail "a Decimal: exit code $code"
    grep -v '^ok ' "$work/out" | sed 's/^/  | /' | tail -20
fi

# A listing too big to hold, a record at a time. The tree of it takes ten times its size, and this has to stay under its size.
build/sloppy build --release -o "$work/speed" tests/xml/speed.slop || exit 1
build/sloppy build --release -o "$work/tool" tests/xml/shape_tool.slop || exit 1
"$work/speed" make "$work/list.xml" 30 || exit 1
tree=$("$work/speed" tree "$work/list.xml")
streamed=$("$work/tool" stream "$work/list.xml" 2>&1)
is "30 MB a record at a time is the records its tree has" "$tree" "${streamed%%, and at most*}"
held=$(printf '%s' "$streamed" | sed -n 's/.*at most \([0-9]*\) MB held$/\1/p')
check "and it holds ${held:-?} MB, where the document is 30" [ "${held:-999}" -lt 16 ]

# A path that can't be read stops the build, at its own line, in a top-level shape, in a function's and for a decoder.
build/sloppy check tests/xml/bad_paths.slop >"$work/bad" 2>&1
is "a program with paths that can't be read doesn't build" 1 $?
said() { check "$1" grep -qF "$2" "$work/bad"; }
said "a path that ends in a /" 'tests/xml/bad_paths.slop:8:21: error: this isn'"'"'t a valid `Path`: there'"'"'s a `/` in `Size/` with no name on one side of it'
said "an attribute in the middle" 'tests/xml/bad_paths.slop:9:20: error: this isn'"'"'t a valid `Path`: `@id` is an attribute, which ends a path'
said "a prefix" 'tests/xml/bad_paths.slop:10:21: error: this isn'"'"'t a valid `Path`: `s3:Tag` has a prefix, and a path says the namespace itself'
said "in a function" 'tests/xml/bad_paths.slop:14:55: error: this isn'"'"'t a valid `Path`: there'"'"'s a `/` in `Owner//ID` with no name on one side of it'
said "for a decoder" 'tests/xml/bad_paths.slop:15:29: error: this isn'"'"'t a valid `Path`: the `{` in `{urn:x` is never closed'
is "and that's all it says" "5 errors" "$(tail -1 "$work/bad")"

# So does a format that can't be: a mistake in the pattern, a letter the field's type hasn't got, a pattern a value can't be read back from, and a field
# that isn't a date or a time, at the top level and in a function.
build/sloppy check tests/xml/bad_formats.slop >"$work/bad" 2>&1
is "a program with formats that can't be doesn't build" 1 $?
said "a letter patterns don't have" 'tests/xml/bad_formats.slop:19:41: error: this isn'"'"'t a valid `xml.Format<time.PlainDate>`: `Q` in `dd.MM.yyyy Q` isn'"'"'t a letter patterns have'
said "an offset for a date" 'tests/xml/bad_formats.slop:20:35: error: this isn'"'"'t a valid `xml.Format<time.PlainDate>`: `XXX` in `yyyy-MM-dd XXX` is an offset, which a `PlainDate` doesn'"'"'t have'
said "a moment with no offset" 'tests/xml/bad_formats.slop:21:37: error: this isn'"'"'t a valid `xml.Format<List<time.Instant>>`: an `Instant` can'"'"'t be read back from `yyyy-MM-dd HH:mm`, which has no offset, so the moment would be a guess: add `XXX`, or use a `PlainDateTime`'
said "a month as one letter" 'tests/xml/bad_formats.slop:22:33: error: this isn'"'"'t a valid `xml.Format<time.PlainDateTime>`: `MMMMM` in `d MMMMM yyyy HH:mm` is a month as one letter, which can'"'"'t be read back'
said "a zone's moment with no zone" 'tests/xml/bad_formats.slop:23:39: error: this isn'"'"'t a valid `xml.Format<time.ZonedDateTime>`: a `ZonedDateTime` can'"'"'t be read back from `yyyy-MM-dd HH:mmXXX`, which has no zone: add `VV`, or use an `Instant`'
said "a number" 'tests/xml/bad_formats.slop:24:41: error: this isn'"'"'t a valid `xml.Format<int>`: a `format` is a pattern for a date or a time, and this field is of type `int`'
said "text" 'tests/xml/bad_formats.slop:25:37: error: this isn'"'"'t a valid `xml.Format<string>`: a `format` is a pattern for a date or a time, and this field is of type `string`'
said "a map of dates" 'tests/xml/bad_formats.slop:26:37: error: this isn'"'"'t a valid `xml.Format<Map<string, time.PlainDate>>`: a `format` is a pattern for a date or a time, and this field is of type `Map<string, time.PlainDate>`'
said "in a function" 'tests/xml/bad_formats.slop:30:77: error: this isn'"'"'t a valid `xml.Format<time.PlainDate>`: `hh` in `hh:mm dd.MM.yyyy` is an hour, which a `PlainDate` doesn'"'"'t have'
is "and that's all it says" "9 errors" "$(tail -1 "$work/bad")"

# So does a type with no place in XML, at the program's call that makes its shape.
build/sloppy check tests/xml/bad_types.slop >"$work/bad" 2>&1
is "a program with types that can't be shapes doesn't build" 1 $?
said "a tuple" 'tests/xml/bad_types.slop:10:14: error: xml.shape for `Pair`: in `Pair`, `both` is of a type that text can'"'"'t be'
said "a list of lists" 'tests/xml/bad_types.slop:11:14: error: xml.shape for `Wide`: in `Wide`, `rows` is of a type that text can'"'"'t be'
is "and that's all it says" "2 errors" "$(tail -1 "$work/bad")"

# What a program pays: nothing without the import, and a server with typed routes and no `xml` has none of it either.
carried build/sloppy tests/image/plain.slop "$work/plain.carries"
check "a server that doesn't import it has none of it" [ -s "$work/plain.carries" ] && check "not even a name" sh -c "! grep -qi 'xml' '$work/plain.carries'"
carried build/sloppy tests/csv/server.slop "$work/typed.carries"
check "nor has one with typed routes" [ -s "$work/typed.carries" ] && check "not even a name there" sh -c "! grep -qi 'xml' '$work/typed.carries'"
# A server that reads XML and answers in something else has the reader and not the writer, which only `http.xml` and a route's `answer` reach.
carried build/sloppy tests/xml/reads_only.slop "$work/reads.carries"
check "a server that reads XML and never answers in it has the reader" grep -q 'isn.t an entity XML has' "$work/reads.carries"
check "and no writer" sh -c "! grep -q 'can.t be written in XML\|xml version=' '$work/reads.carries'"
# The same in bytes: the one that also answers with its document is bigger by the writer, about 40 KB. Were the writer always there, both would be the same.
sed 's|\.get("/", |.get("/doc", req => http.xml(doc)).get("/", |' tests/xml/reads_only.slop >"$work/answers.slop"
build/sloppy build --release -o "$work/reads" tests/xml/reads_only.slop || exit 1
build/sloppy build --release -o "$work/answers" "$work/answers.slop" || exit 1
writer=$(($(stat -c %s "$work/answers") - $(stat -c %s "$work/reads")))
check "so answering in XML once adds the writer, $writer bytes, which never answering doesn't have" [ "$writer" -gt 20000 ]
# It imports only `shape`, which describes a type and reaches nothing outside the program either.
sed 's|//.*||; /^import std\/shape as described *$/d' lib/xml_shape.slop >"$work/code"
check "the library reaches no file, socket, process or C" sh -c "! grep -nE '(^|[^A-Za-z.])(fs|env|stdin|stdout|stderr|program)\.|^import |^extern |blocking fn' '$work/code'"
# A format's reader and writer are only in a program that gives a field one: the same server with dates and no format has none of it. `json.Format`'s own rule is a `__where_Format` too, so that name isn't looked for.
sed 's/, format: "[^"]*"//' tests/xml/server.slop >"$work/unformatted.slop"
carried build/sloppy tests/xml/server.slop "$work/formatted.carries"
check "a server with a format has its reader" grep -q '^fn readFields$' "$work/formatted.carries"
carried build/sloppy "$work/unformatted.slop" "$work/unformatted.carries"
check "and one with dates and no format hasn't" sh -c "[ -s '$work/unformatted.carries' ] && ! grep -q '^fn .*\(readFields\|unread\|readProblem\)$' '$work/unformatted.carries'"

# XML over `http`, from outside.
server=$work/server
build/sloppy build --sanitize -o "$server" tests/xml/server.slop || exit 1
"$server" document >"$work/openapi.json" 2>"$work/err"
if cmp -s "$work/openapi.json" tests/xml/openapi.expect; then
    pass "the OpenAPI document has each route's kinds of content, and each field's element or attribute"
else
    fail "the OpenAPI document"
    diff tests/xml/openapi.expect "$work/openapi.json" | head -30
fi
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
asked() { # what to ask for, then curl's arguments. Leaves the body and headers in $work, and prints the status line
    local path=$1
    shift
    curl -sS --max-time 30 -D "$work/head" -o "$work/body" "$@" "$url$path"
    head -1 "$work/head" | tr -d '\r'
}
same() { # what it shows, then what the body should be, as `printf` takes it
    printf "$2" >"$work/wanted"
    if cmp -s "$work/wanted" "$work/body"; then pass "$1"; else fail "$1: got $(cat "$work/body")"; fi
}
declared='<?xml version="1.0" encoding="UTF-8"?>\n'
mine=$declared'<Contents xmlns="http://s3.amazonaws.com/doc/2006-03-01/" etag="&quot;abc&quot;"><Key>mine</Key><Size>4</Size><LastModified>2026-11-20T10:00:00Z</LastModified><Owner><DisplayName>blåbær &amp; co</DisplayName></Owner><Tagging><Tag name="a" weight="1"/></Tagging><Label>x</Label><Label>y</Label></Contents>'
mineJson='{"key":"mine","size":4,"modified":"2026-11-20T10:00:00Z","owner":"blåbær & co","tags":[{"name":"a","weight":1}],"etag":"\\"abc\\"","labels":["x","y"]}'
put='<Put><Key>k</Key><Size>3</Size><Tagging><Tag name="t" weight="2"/></Tagging></Put>'
made=$declared'<Contents xmlns="http://s3.amazonaws.com/doc/2006-03-01/" etag=""><Key>k</Key><Size>3</Size><LastModified>2026-11-20T10:00:00Z</LastModified><Tagging><Tag name="t" weight="2"/></Tagging></Contents>'
problem=$declared'<problem xmlns="urn:ietf:rfc:7807"><type>about:blank</type>'

is "a typed route answers" "HTTP/1.1 200 OK" "$(asked /objects/mine)"
same "in XML, from its shape" "$mine"
is "and says what it is" "application/xml; charset=utf-8" "$(header content-type)"
is "to a client that asks for XML among other things" "HTTP/1.1 200 OK" "$(asked /objects/mine -H 'Accept: text/html, application/xhtml+xml, application/xml;q=0.9, */*;q=0.8')"
same "the same" "$mine"
is "to one that takes anything" "HTTP/1.1 200 OK" "$(asked /objects/mine -H 'Accept: */*')"
is "and to one that says text/xml" "HTTP/1.1 200 OK" "$(asked /objects/mine -H 'Accept: text/xml')"
is "a client that only takes JSON is told this isn't" "HTTP/1.1 406 Not Acceptable" "$(asked /objects/mine -H 'Accept: application/json')"
same "in JSON, as that's what it reads" '{"type":"about:blank","title":"Not Acceptable","status":406,"code":"not_acceptable","detail":"This is answered in `application/xml`."}'
is "and so is one that refuses XML by name" "HTTP/1.1 406 Not Acceptable" "$(asked /objects/mine -H 'Accept: application/xml;q=0, */*;q=0')"
is "an error the handler gives has its status" "HTTP/1.1 404 Not Found" "$(asked /objects/none)"
same "and is a problem in XML, with its fields" "$problem"'<title>Not Found</title><status>404</status><code>no_such_object</code><key>none</key></problem>'
is "which says so" "application/problem+xml; charset=utf-8" "$(header content-type)"

is "a body is read through its shape" "HTTP/1.1 201 Created" "$(asked /objects -H 'Content-Type: application/xml' --data-binary "$put")"
same "and what's made of it is sent back" "$made"
is "with where it is" "/objects/k" "$(header location)"
is "text/xml is XML too, whatever it says of its characters" "HTTP/1.1 201 Created" "$(asked /objects -H 'Content-Type: text/xml; charset=UTF-8' --data-binary "$put")"
is "and so is anything that ends in +xml" "HTTP/1.1 201 Created" "$(asked /objects -H 'Content-Type: application/vnd.example+xml' --data-binary "$put")"
is "and a body that doesn't say" "HTTP/1.1 201 Created" "$(asked /objects -H 'Content-Type:' --data-binary "$put")"
if command -v iconv >/dev/null; then
    # The byte order mark is written here, since musl's iconv gives "UTF-16" none and glibc's does.
    is "in UTF-16, as its first bytes say" "HTTP/1.1 201 Created" "$({ printf '\377\376'; printf '%s' "$put" | iconv -f UTF-8 -t UTF-16LE; } | asked /objects -H 'Content-Type: application/xml' --data-binary @-)"
    same "the same thing" "$made"
else
    skip "a body in UTF-16: there's no iconv to make one with"
fi
is "a body that says it's JSON isn't taken" "HTTP/1.1 415 Unsupported Media Type" "$(asked /objects -H 'Content-Type: application/json' --data-binary '{"key":"k","size":3,"tags":[]}')"
is "nor is a form" "HTTP/1.1 415 Unsupported Media Type" "$(asked /objects --data-binary "$put")"
is "a value that doesn't fit is a 400" "HTTP/1.1 400 Bad Request" "$(asked /objects -H 'Content-Type: application/xml' --data-binary '<Put><Key>k</Key>
  <Size>three</Size></Put>')"
same "which says where, as an element and as a line" "$problem"'<title>Bad Request</title><status>400</status><code>invalid_request</code><problems><i><fields><i>/Put/Size</i></fields><code>invalid</code><message>line 2, column 3: this has to be a whole number</message><in>body</in></i></problems></problem>'
is "an element that isn't there is" "HTTP/1.1 400 Bad Request" "$(asked /objects -H 'Content-Type: application/xml' --data-binary '<Put><Key>k</Key><Tagging><Tag name="t"/></Tagging><Size>3</Size></Put>')"
same "which says what's missing from where" "$problem"'<title>Bad Request</title><status>400</status><code>invalid_request</code><problems><i><fields><i>/Put/Tagging/Tag</i></fields><code>invalid</code><message>line 1, column 27: there'"'"'s no `weight` attribute here, and there has to be one</message><in>body</in></i></problems></problem>'
is "another root is" "HTTP/1.1 400 Bad Request" "$(asked /objects -H 'Content-Type: application/xml' --data-binary '<Contents/>')"
same "which says what was wanted" "$problem"'<title>Bad Request</title><status>400</status><code>invalid_request</code><problems><i><fields><i>/Contents</i></fields><code>invalid</code><message>line 1, column 1: this has to be a `&lt;Put&gt;`</message><in>body</in></i></problems></problem>'
is "what isn't XML is" "HTTP/1.1 400 Bad Request" "$(asked /objects -H 'Content-Type: application/xml' --data-binary '<Put><Key>k</Key><Size>3</Put>')"
same "which says why, and where" "$problem"'<title>Bad Request</title><status>400</status><code>invalid_request</code><problems><i><fields/><code>invalid_xml</code><message>line 1, column 25: this closing tag doesn'"'"'t match the element that'"'"'s open</message><in>body</in></i></problems></problem>'
is "an entity a DOCTYPE declares is" "HTTP/1.1 400 Bad Request" "$(asked /objects -H 'Content-Type: application/xml' --data-binary '<!DOCTYPE Put [<!ENTITY x SYSTEM "file:///etc/passwd">]><Put><Key>&x;</Key><Size>3</Size></Put>')"
check "and nothing was read for it" sh -c "grep -q 'invalid_xml' '$work/body' && ! grep -q 'root:' '$work/body'"
is "an entity XML hasn't got is" "HTTP/1.1 400 Bad Request" "$(asked /objects -H 'Content-Type: application/xml' --data-binary '<Put><Key>&secretname;</Key><Size>3</Size></Put>')"
same "which says what's wrong and where, and doesn't quote it" "$problem"'<title>Bad Request</title><status>400</status><code>invalid_request</code><problems><i><fields/><code>invalid_xml</code><message>line 1, column 11: this isn'"'"'t an entity XML has, which are `&amp;lt;`, `&amp;gt;`, `&amp;amp;`, `&amp;quot;` and `&amp;apos;`, and what a DOCTYPE declares isn'"'"'t read</message><in>body</in></i></problems></problem>'
check "so the name sent isn't sent back" sh -c "! grep -q 'secretname' '$work/body'"
is "and so is a prefix never declared" "HTTP/1.1 400 Bad Request" "$(asked /objects -H 'Content-Type: application/xml' --data-binary '<Put><secretprefix:Key>k</secretprefix:Key><Size>3</Size></Put>')"
same "which doesn't quote the name either" "$problem"'<title>Bad Request</title><status>400</status><code>invalid_request</code><problems><i><fields/><code>invalid_xml</code><message>line 1, column 7: this name'"'"'s prefix isn'"'"'t declared, as an `xmlns:` with the prefix on this element or one around it would</message><in>body</in></i></problems></problem>'
is "nesting past the reader's limit is" "HTTP/1.1 413 Content Too Large" "$(printf '<a>%.0s' $(seq 1 200) | asked /objects -H 'Content-Type: application/xml' --data-binary @-)"
check "which names the limit" grep -q 'it.s nested more than 128 deep' "$work/body"
is "no body is" "HTTP/1.1 400 Bad Request" "$(asked /objects -X POST -H 'Content-Type: application/xml')"
same "which says what goes there" "$problem"'<title>Bad Request</title><status>400</status><code>invalid_request</code><problems><i><fields/><code>missing</code><message>there'"'"'s no body, and this takes a `&lt;Put&gt;` element</message><in>body</in></i></problems></problem>'
head -c 2000000 /dev/zero | tr '\0' 'x' >"$work/big"
is "a body past the server's limit never gets that far" "HTTP/1.1 413 Content Too Large" "$(asked /objects -H 'Content-Type: application/xml' --data-binary "@$work/big")"
is "a route that gives nothing" "HTTP/1.1 204 No Content" "$(asked /objects/x -X DELETE)"

is "a route with both answers in XML unless asked" "HTTP/1.1 200 OK" "$(asked /both/mine)"
same "as the other does" "$mine"
is "and says the answer depends on what's asked" "Accept" "$(header vary)"
is "in JSON when that's asked for" "HTTP/1.1 200 OK" "$(asked /both/mine -H 'Accept: application/json')"
same "the same value" "$mineJson"
is "which says what it is" "application/json" "$(header content-type)"
asked /both/mine -H 'Accept: application/json;q=0.5, application/xml' >/dev/null
same "in whichever is wanted more" "$mine"
asked /both/mine -H 'Accept: application/xml;q=0.5, application/json' >/dev/null
same "either way round" "$mineJson"
asked /both/mine -H 'Accept: application/*' >/dev/null
same "and in XML when it's all the same to the client" "$mine"
is "a client that takes neither is told" "HTTP/1.1 406 Not Acceptable" "$(asked /both/mine -H 'Accept: image/png')"
is "its errors are JSON to a client that asked for JSON" "HTTP/1.1 404 Not Found" "$(asked /both/none -H 'Accept: application/json')"
same "as any route's are" '{"type":"about:blank","title":"Not Found","status":404,"code":"no_such_object","key":"none"}'
is "a JSON body, answered in XML" "HTTP/1.1 200 OK" "$(asked /both -X PUT -H 'Content-Type: application/json' -H 'Accept: application/xml' --data-binary '{"key":"k","size":3,"tags":[{"name":"t","weight":2}]}')"
same "is the same thing" "$made"
is "an XML body, answered in JSON" "HTTP/1.1 200 OK" "$(asked /both -X PUT -H 'Content-Type: application/xml' -H 'Accept: application/json' --data-binary "$put")"
same "is too" '{"key":"k","size":3,"modified":"2026-11-20T10:00:00Z","owner":null,"tags":[{"name":"t","weight":2}],"etag":"","labels":[]}'
is "a JSON body that doesn't fit" "HTTP/1.1 400 Bad Request" "$(asked /both -X PUT -H 'Content-Type: application/json' -H 'Accept: application/json' --data-binary '{"key":"k","size":"3","tags":[]}')"
same "says so as JSON's problems do" '{"type":"about:blank","title":"Bad Request","status":400,"code":"invalid_request","problems":[{"fields":["size"],"code":"wrong_type","message":"this has to be a whole number, and it'"'"'s text","in":"body"}]}'
is "and a body that's neither" "HTTP/1.1 415 Unsupported Media Type" "$(asked /both -X PUT -H 'Content-Type: text/plain' --data-binary hello)"

invoice='<Invoice issued="24.11.2026"><Number>17</Number><Payment at="2026-11-24 14:05+01:00"/></Invoice>'
is "a date in a format of its own is read from a body" "HTTP/1.1 200 OK" "$(asked /invoices -X PUT -H 'Content-Type: application/xml' --data-binary "$invoice")"
same "and written in it, a moment in UTC" "$declared"'<Invoice issued="24.11.2026"><Number>17</Number><DueDate>8 Dec 2026</DueDate><Payment at="2026-11-24 13:05Z"/></Invoice>'
is "in JSON" "HTTP/1.1 200 OK" "$(asked /invoices -X PUT -H 'Content-Type: application/xml' -H 'Accept: application/json' --data-binary "$invoice")"
same "it's what JSON has for a date anywhere else" '{"number":17,"issued":"2026-11-24","due":"2026-12-08","paid":["2026-11-24T13:05:00Z"]}'
is "a JSON body" "HTTP/1.1 200 OK" "$(asked /invoices -X PUT -H 'Content-Type: application/json' -H 'Accept: application/xml' --data-binary '{"number":17,"issued":"2026-11-24","paid":[]}')"
same "is answered in the format" "$declared"'<Invoice issued="24.11.2026"><Number>17</Number><DueDate>8 Dec 2026</DueDate></Invoice>'
is "a date that isn't in the format is a 400" "HTTP/1.1 400 Bad Request" "$(asked /invoices -X PUT -H 'Content-Type: application/xml' --data-binary '<Invoice issued="2026-11-24"><Number>17</Number></Invoice>')"
same "which says where, and what was wanted" "$problem"'<title>Bad Request</title><status>400</status><code>invalid_request</code><problems><i><fields><i>/Invoice/@issued</i></fields><code>invalid</code><message>line 1, column 1: this isn'"'"'t a date written as `dd.MM.yyyy`, such as `24.11.2026`: `.` goes at byte 2, and isn'"'"'t there</message><in>body</in></i></problems></problem>'
is "and so is a moment with no offset" "HTTP/1.1 400 Bad Request" "$(asked /invoices -X PUT -H 'Content-Type: application/xml' --data-binary '<Invoice issued="24.11.2026"><Number>17</Number>
<Payment at="2026-11-24 14:05"/></Invoice>')"
same "which says the offset is missing" "$problem"'<title>Bad Request</title><status>400</status><code>invalid_request</code><problems><i><fields><i>/Invoice/Payment/@at</i></fields><code>invalid</code><message>line 2, column 1: this isn'"'"'t a moment written as `yyyy-MM-dd HH:mmXXX`, such as `2026-11-24 14:05Z`: it ends where the offset goes</message><in>body</in></i></problems></problem>'
is "an element that isn't there is a 400" "HTTP/1.1 400 Bad Request" "$(asked /invoices -X PUT -H 'Content-Type: application/xml' --data-binary '<Invoice issued="24.11.2026"/>')"
same "which names it as the body spells it, and nothing of the program's" "$problem"'<title>Bad Request</title><status>400</status><code>invalid_request</code><problems><i><fields><i>/Invoice</i></fields><code>invalid</code><message>line 1, column 1: there'"'"'s no `Number` element here, and there has to be one</message><in>body</in></i></problems></problem>'
is "so is one that's there twice" "HTTP/1.1 400 Bad Request" "$(asked /invoices -X PUT -H 'Content-Type: application/xml' --data-binary '<Invoice issued="24.11.2026"><Number>17</Number><DueDate>8 Dec 2026</DueDate><DueDate>9 Dec 2026</DueDate></Invoice>')"
same "which points at the second, by the name it has in the body" "$problem"'<title>Bad Request</title><status>400</status><code>invalid_request</code><problems><i><fields><i>/Invoice/DueDate[2]</i></fields><code>invalid</code><message>line 1, column 78: this is the second of 2 here, and there can only be one</message><in>body</in></i></problems></problem>'
check "and doesn't name the field it's for" sh -c "! grep -q '\`due\`' '$work/body'"
is "and one with elements where text goes" "HTTP/1.1 400 Bad Request" "$(asked /invoices -X PUT -H 'Content-Type: application/xml' --data-binary '<Invoice issued="24.11.2026"><Number><n>17</n></Number></Invoice>')"
same "which says what it has to be" "$problem"'<title>Bad Request</title><status>400</status><code>invalid_request</code><problems><i><fields><i>/Invoice/Number</i></fields><code>invalid</code><message>line 1, column 30: this has to be text, and it has elements in it</message><in>body</in></i></problems></problem>'

is "a guard's refusal comes first" "HTTP/1.1 401 Unauthorized" "$(asked /guarded/x)"
same "as a problem in XML" "$problem"'<title>Unauthorized</title><status>401</status><code>no_token</code></problem>'
is "and what it lets through is answered" "HTTP/1.1 200 OK" "$(asked /guarded/mine -H 'Authorization: yes')"
same "as before" "$mine"

is "a handler can answer with a document" "HTTP/1.1 200 OK" "$(asked /document)"
same "which is sent as it's written" "$declared"'<feed xmlns="http://www.w3.org/2005/Atom">a &lt; b</feed>'
is "as XML" "application/xml; charset=utf-8" "$(header content-type)"
asked /element >/dev/null
same "or an element" "$declared"'<point x="1"/>'
asked /response >/dev/null
same "or a response made of one, laid out" "$declared"'<list>\n  <item/>\n</list>\n'
is "with a header of its own" "by hand" "$(header x-made)"

kill -TERM "$pid"
wait "$pid"
if grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked \|panic' "$work/server-err"; then
    fail "a sanitizer had something to say about the server"
    sed 's/^/  | /' "$work/server-err" | tail -30
else
    pass "the sanitizers had nothing to say about the server"
fi

if [ "${1:-}" = "--speed" ]; then
    megabytes=$(($(wc -c <"$work/list.xml") / 1000000))
    timed() { # what to call it, then a command
        local what=$1 started ms
        shift
        started=$(date +%s%N)
        "$@" >"$work/said" || fail "$what"
        ms=$((($(date +%s%N) - started) / 1000000))
        echo "$what: $megabytes MB in $ms ms, which is $((megabytes * 1000 / (ms + 1))) MB/s, and it said: $(cat "$work/said")"
    }
    echo "load average: $(cut -d' ' -f1-3 /proc/loadavg)"
    timed "a tree, walked" "$work/speed" tree "$work/list.xml"
    timed "records, from the whole document" "$work/tool" typed "$work/list.xml"
    timed "records, a piece at a time" "$work/tool" stream "$work/list.xml"
fi
rm -f "$work/list.xml" "$work/big"

if [ "$failures" -gt 0 ]; then
    echo "FAILED tests/xml shapes: $failures"
    exit 1
fi
echo "ok tests/xml shapes"
