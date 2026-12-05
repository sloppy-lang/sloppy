#!/usr/bin/env bash
# Tests the chat example running: a real server under ASan and UBSan, curl as its clients, and nothing fetched. The client's types, typecheck and build need its
# packages, so they only run after `bun install` in web/; otherwise this says it skipped them. No browser is involved: README.md says how to try one.
set -u
guard_seconds=300
. "$(dirname "$0")/../../compiler/tests/guard.sh"
if [ "$(uname -s)" != Linux ]; then
    skip_all "chat: this looks in /proc"
fi
here=$(cd "$(dirname "$0")" && pwd)
compiler=$(cd "$here/../../compiler" && pwd)
sloppy=${SLOPPY:-$compiler/build/sloppy}
work=$compiler/build/chat-test
rm -rf "$work"
mkdir -p "$work/run/web/dist/assets" "$work/run/web/dist/some"
ulimit -c 0
export SLOPPY_CHECK_LEAKS=1

test_area="chat"
within() { # seconds, then a command to keep trying
    local until_ms=$(($(date +%s%3N) + $1 * 1000))
    shift
    until "$@"; do
        [ "$(date +%s%3N)" -lt "$until_ms" ] || return 1
        sleep 0.01
    done
}
hears() { grep -qF -- "$2" "$1" 2>/dev/null; }

"$sloppy" build --sanitize -o "$work/chat" "$here/main.slop" || exit 1

# Before there's a `web/dist`, since the client's build needs the document.
(cd "$work" && ./chat "$work/document.json") || fail "it didn't write its document"
check "the document says it's a stream" hears "$work/document.json" '"text/event-stream"'
check "with messages in it" hears "$work/document.json" '"$ref": "#/components/schemas/Message"'

# It serves `web/dist` in the directory it's run from.
echo '<title>fixture</title>' >"$work/run/web/dist/index.html"
echo 'console.log("app")' >"$work/run/web/dist/assets/app.js"
pid=
clients=()
clean_up() {
    local one
    for one in ${clients[@]+"${clients[@]}"} $pid; do kill -KILL "$one" 2>/dev/null; done
    wait 2>/dev/null
}
trap clean_up EXIT
start() {
    (cd "$work/run" && PORT=0 exec "$work/chat") 2>"$work/err" &
    pid=$!
    port=
    for _ in $(seq 1 1000); do
        port=$(sed -n 's/^listening on http:\/\/127.0.0.1://p' "$work/err")
        [ -n "$port" ] && return
        sleep 0.01
    done
    fail "it didn't start"
    cat "$work/err"
    exit 1
}
start
base=http://127.0.0.1:$port
say() { curl -sS --max-time 10 -H 'Content-Type: application/json' -d "{\"author\":\"$1\",\"text\":\"$2\"}" "$base/api/messages"; }
listen() { # a file for what it hears, then curl's arguments. Sets `client`
    local into=$1
    shift
    curl -sS -N --max-time 60 -o "$into" "$@" 2>/dev/null &
    client=$!
    clients+=("$client")
}

# The latest messages, on load.
is "nothing to begin with" "[]" "$(curl -sS --max-time 10 "$base/api/messages")"
is "a message" 201 "$(curl -sS --max-time 10 -o "$work/said" -w '%{http_code}' -d '{"author":"ada","text":"first"}' "$base/api/messages")"
is "which says what it became" '{"id":1,"author":"ada","text":"first"}' "$(cat "$work/said")"
is "and it's there on load" '[{"id":1,"author":"ada","text":"first"}]' "$(curl -sS --max-time 10 "$base/api/messages")"
is "what's wrong with one is said" 400 "$(curl -sS --max-time 10 -o /dev/null -w '%{http_code}' -d '{"author":"ada"}' "$base/api/messages")"

# Two clients, and a message from one reaching the other.
listen "$work/a" -D "$work/a-head" "$base/api/messages/stream?after=1"
a=$client
listen "$work/b" "$base/api/messages/stream?after=1"
b=$client
check "the first is connected" within 10 hears "$work/a" ": connected"
check "the second is too" within 10 hears "$work/b" ": connected"
is "one says something" '{"id":2,"author":"grace","text":"hello"}' "$(say grace hello)"
check "the other hears it" within 5 hears "$work/b" 'data: {"id":2,"author":"grace","text":"hello"}'
check "and so does the first, as anyone sending it would" within 5 hears "$work/a" 'data: {"id":2,"author":"grace","text":"hello"}'
is "the wire: its id, then its data, then a blank line" "$(printf ': connected\n\nid: 2\ndata: {"id":2,"author":"grace","text":"hello"}\n\n')" "$(cat "$work/b")"
check "the head says what it is" hears "$work/a-head" "Content-Type: text/event-stream"
check "and not to keep it" hears "$work/a-head" "Cache-Control: no-store"
check "with no length" bash -c "! grep -qi '^content-length' '$work/a-head'"

# A client leaving is noticed even with nothing to send it, and leaves nothing behind.
fds() { ls "/proc/$pid/fd" | wc -l; }
fewer_than_both() { [ "$(fds)" -lt "$with_both" ]; }
with_both=$(fds)
kill -TERM "$a"
wait "$a" 2>/dev/null
check "one leaves, and its descriptor goes" within 2 fewer_than_both
is "the other carries on" '{"id":3,"author":"grace","text":"still"}' "$(say grace still)"
check "and hears" within 5 hears "$work/b" 'data: {"id":3,"author":"grace","text":"still"}'

# Reconnecting. A browser sends the last id it saw, which is ahead of the URL's.
for i in $(seq 4 60); do say ada "$i" >/dev/null; done
is "only the last 50 are kept" "50 11 60" "$(curl -sS --max-time 10 "$base/api/messages" | grep -o '"id":[0-9]*' | sed 's/"id"://' | awk 'NR == 1 { first = $0 } { last = $0 } END { print NR, first, last }')"
listen "$work/back" -H 'Last-Event-ID: 58' "$base/api/messages/stream?after=1"
check "back, with what was missed" within 5 hears "$work/back" 'data: {"id":60,'
check "and not what wasn't" bash -c "! grep -q '\"id\":58,' '$work/back' && grep -q '\"id\":59,' '$work/back'"
listen "$work/after" "$base/api/messages/stream?after=59"
check "or from where the page's load left off" within 5 hears "$work/after" 'data: {"id":60,'
check "and no further back" bash -c "! grep -q '\"id\":59,' '$work/after'"

# `.static`, with the single-page fallback, and paths that shouldn't get the page.
content_type() { curl -sS --max-time 10 -o /dev/null -w '%{http_code} %{content_type}' "$base$1"; }
is "the page" "200 text/html; charset=utf-8" "$(content_type /)"
is "what it loads" "200 text/javascript; charset=utf-8" "$(content_type /assets/app.js)"
is "a path of the client's own gets the page" "<title>fixture</title>" "$(curl -sS --max-time 10 "$base/some/place")"
is "a wrong URL under the API doesn't" "404 application/problem+json" "$(content_type /api/nothing)"
is "its own document" "$(cat "$work/document.json")" "$(curl -sS --max-time 10 "$base/api/openapi.json")"

# Stopped with clients still connected: it stops at once, not at the end of its drain, and frees everything.
before=$(date +%s%3N)
kill -TERM "$pid"
wait "$pid"
code=$?
took=$(($(date +%s%3N) - before))
pid=
if [ "$code" -eq 0 ] && [ "$took" -lt 2500 ]; then pass "stopped in $took ms with clients connected"; else fail "stopping: exit $code after $took ms"; fi
check "nothing for the sanitizers" bash -c "! grep -qE 'AddressSanitizer|LeakSanitizer|runtime error' '$work/err'"
for one in "${clients[@]}"; do wait "$one" 2>/dev/null; done
pass "and all its clients have been told"

# The client, if its packages are here. Nothing here fetches them.
tools=$here/web/node_modules/.bin
if command -v node >/dev/null && [ -x "$tools/tsc" ] && [ -x "$tools/vite" ] && [ -x "$tools/openapi-typescript" ]; then
    (cd "$here/web" && "$tools/openapi-typescript" "$work/document.json" -o src/api.d.ts >/dev/null 2>&1) && pass "types from its document" || fail "types from its document"
    (cd "$here/web" && "$tools/tsc" --noEmit) && pass "the client typechecks against them" || fail "the client doesn't typecheck against them"
    if (cd "$here/web" && "$tools/vite" build --logLevel warn --outDir "$work/run/web/dist" --emptyOutDir); then pass "the client builds"; else fail "the client doesn't build"; fi
    start
    base=http://127.0.0.1:$port
    page=$(curl -sS --max-time 10 "$base/")
    script=$(printf '%s' "$page" | sed -n 's/.*src="\(\/assets\/[^"]*\.js\)".*/\1/p')
    is "the page it built is served, and what it loads" "200 text/javascript; charset=utf-8" "$(content_type "$script")"
    kill -TERM "$pid"
    wait "$pid"
    pid=
else
    skip "chat: the client's types, typecheck and build, because web/node_modules isn't here. \`bun install --frozen-lockfile\` in web/ fetches them"
fi

if [ "$failures" -gt 0 ]; then
    echo "FAILED chat: $failures"
    sed 's/^/  | /' "$work/err" | tail -20
    exit 1
fi
echo "ok chat"
