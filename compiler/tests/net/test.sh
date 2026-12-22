#!/usr/bin/env bash
# `import std/net`'s `Connection.split`: the tests in tests/net/halves.slop, where a reader and writers are on different tasks and cores, every order of closing is
# tried, the other end hangs up, resets and stops reading, and each half is stopped in each call that waits, with no descriptor left open. Then the same halves over
# TLS, against `openssl s_server`, with a change of keys between lines, and over a Unix socket. All under ASan and UBSan with leak checking, and with --release,
# whose free lists ASan bypasses. Then under ThreadSanitizer. And the rename that came with it: what a program that still says `net.Conn` is told, and that
# `sloppy fix` writes it. And `net.connect`'s time, in tests/net/connect.slop, with a resolver of its own: a lookup under the timeout and walked away from, the time
# shared among a name's addresses, and loading what TLS trusts under the connection's timeout.
#
#   SLOPPY_NET_FLAVOURS=--release     only that build
set -u
guard_seconds=1500
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
work=$PWD/build/net
rm -rf "$work"
mkdir -p "$work"
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$PWD/build/xdg}
export SLOPPY_CHECK_LEAKS=1
test_area="net"
no_reports() { ! grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked ' "$1"; }

within() { # seconds, then a command to keep trying
    local deadline=$((SECONDS + $1))
    shift
    until "$@"; do
        [ "$SECONDS" -lt "$deadline" ] || return 1
        sleep 0.05
    done
}

started=()
# A Unix socket's path is at most 107 bytes, which a build directory's can be longer than.
sockets=$(mktemp -d)
clean_up() {
    [ "${#started[@]}" -gt 0 ] && kill "${started[@]}" 2>/dev/null
    wait 2>/dev/null
    rm -rf "$sockets"
}
trap clean_up EXIT

# What a program written before the rename is told, and that `sloppy fix` writes it.
mkdir -p "$work/old"
printf 'import std/net\n\nfn first(conn: net.Conn): Result<string?, Error> {\n  return conn.readLine()\n}\n\nfn main() {\n  let _ = first\n}\n' >"$work/old/main.slop"
build/sloppy check "$work/old/main.slop" >"$work/old.out" 2>&1
check "\`net.Conn\` says what it's called now" grep -q "help: It's \`net.Connection\` now." "$work/old.out"
build/sloppy fix "$work/old/main.slop" >"$work/fix.out" 2>&1
check "and \`sloppy fix\` writes it" grep -q 'fn first(conn: net.Connection)' "$work/old/main.slop"
check "which then checks" build/sloppy check "$work/old/main.slop"

run_tests() { # a flavour, a file, how many must pass, and what to call it
    timeout -k 5 900 build/sloppy test "$1" "tests/net/$2" >"$work/out" 2>&1
    local code=$?
    if [ "$code" -eq 0 ] && grep -q "^$3 passed, 0 failed" "$work/out" && no_reports "$work/out"; then
        pass "$1 $2: $(tail -1 "$work/out")"
    else
        fail "$1 $2: exit code $code, and it has to say \`$3 passed, 0 failed\`"
        grep -v '^ok \|^net: panic' "$work/out" | cut -c1-400 | sed 's/^/  | /' | tail -40
        cp "$work/out" "$work/failed-$2$1.out"
    fi
}

# The servers the TLS tests talk to. One sends each line back reversed. The other sends what's typed here, and changes keys when a line is `K` or `k`.
tls=false
if pkg-config --exists openssl && command -v openssl >/dev/null; then
    # Only `localhost` is in it.
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout "$work/key.pem" -out "$work/cert.pem" -days 2 -subj /CN=localhost \
        -addext "subjectAltName=DNS:localhost" 2>/dev/null && tls=true
else
    skip "the halves over TLS: there's no OpenSSL to build with, or no \`openssl\` to be the server"
fi
export NET_TLS_CA=$work/cert.pem
port_of() { sed -n 's/^ACCEPT .*:\([0-9]*\)$/\1/p' "$1" | head -1; }
has_port() { [ -n "$(port_of "$1")" ]; }
start_rev() {
    openssl s_server -accept 127.0.0.1:0 -cert "$work/cert.pem" -key "$work/key.pem" -rev </dev/null >"$work/rev.out" 2>&1 &
    started+=($!)
    within 10 has_port "$work/rev.out" || return 1
    export NET_TLS_REV
    NET_TLS_REV=$(port_of "$work/rev.out")
}
# Types four lines to the client once it's there, a line at a time as each has to be read by itself, with a change of keys between them: one that asks the client
# to change its own too, one that doesn't, and two at once. The client is there once tls.slop is built and has got to that test, which on a busy machine can be
# minutes, so this waits until it's there or tls.slop has finished without it.
records_sent() { grep -a -c '^>>> TLS 1.2, RecordHeader' "$work/keys.out"; }
keys_answered() { grep -a -c '^<<< .*KeyUpdate' "$work/keys.out"; }
keys_both_answered() { [ "$(keys_answered)" -ge 2 ]; }
type_lines() {
    until grep -q '^ready$' "$work/keys.out"; do
        [ -e "$work/keys_done" ] && return 1
        sleep 0.05
    done
    # The server has read a line by itself once it has sent the record that came of it, a line's or a change of keys'. One typed before that can be read
    # together with a `K`, which is then all the server makes of them: on a busy machine a fifth of a second between them wasn't enough, and `two` was lost.
    local line before waited
    for line in one K two k three K K four; do
        # The client is done once it has read `four`, so what it was asked before that has to be answered first. Two is all it has to say: see below.
        if [ "$line" = four ]; then within 30 keys_both_answered; fi
        before=$(records_sent)
        printf '%s\n' "$line" >&7
        waited=0
        until [ "$(records_sent)" -gt "$before" ]; do
            [ -e "$work/keys_done" ] && return 1
            waited=$((waited + 1))
            [ "$waited" -lt 600 ] || return 1
            sleep 0.05
        done
    done
}
start_keys() {
    rm -f "$work/typed" "$work/keys_done"
    mkfifo "$work/typed"
    openssl s_server -accept 127.0.0.1:0 -cert "$work/cert.pem" -key "$work/key.pem" -msg <"$work/typed" >"$work/keys.out" 2>&1 &
    started+=($!)
    exec 7>"$work/typed"
    within 10 has_port "$work/keys.out" || return 1
    export NET_TLS_KEYS
    NET_TLS_KEYS=$(port_of "$work/keys.out")
    type_lines &
    typing=$!
}

unix=false
if command -v python3 >/dev/null; then
    export NET_UNIX_ECHO=$sockets/echo NET_UNIX_HOLD=$sockets/hold
    python3 -u tests/net/unix_echo.py "$NET_UNIX_ECHO" >"$work/unix.out" 2>&1 &
    started+=($!)
    python3 -u tests/net/unix_echo.py "$NET_UNIX_HOLD" hold >"$work/hold.out" 2>&1 &
    started+=($!)
    within 10 grep -q listening "$work/unix.out" && within 10 grep -q listening "$work/hold.out" && unix=true
fi
$unix || { skip "the halves of a Unix socket: there's no python3 to be the other end"; unset NET_UNIX_ECHO NET_UNIX_HOLD; }

# The servers in tests/net/tls_peer.c: one that goes on after the client's goodbye, with a change of keys, one that reads nothing until a write to it has run out
# of time, one that reads late and says whether the goodbye came whole, and one that changes keys after a write to it was cut.
peer_port() { sed -n 's/^port \([0-9]*\)$/\1/p' "$1" | head -1; }
late_seen=0
late_heard() { [ "$(grep -c -v '^port ' "$work/late.out")" -ge "$1" ]; }
peer_up() { [ -n "$(peer_port "$1")" ]; }
start_peers() {
    ${SLOPPY_CC:-clang} -O1 -g -w tests/net/tls_peer.c $(pkg-config --cflags --libs openssl) -o "$work/tls_peer" || return 1
    "$work/tls_peer" after "$work/cert.pem" "$work/key.pem" >"$work/after.out" 2>&1 &
    started+=($!)
    "$work/tls_peer" stall "$work/cert.pem" "$work/key.pem" >"$work/stall.out" 2>&1 &
    started+=($!)
    "$work/tls_peer" late "$work/cert.pem" "$work/key.pem" >"$work/late.out" 2>&1 &
    started+=($!)
    "$work/tls_peer" cutkeys "$work/cert.pem" "$work/key.pem" >"$work/cutkeys.out" 2>&1 &
    started+=($!)
    for peer in after stall late cutkeys; do
        within 10 peer_up "$work/$peer.out" || return 1
    done
    export NET_TLS_AFTER NET_TLS_STALL NET_TLS_LATE NET_TLS_CUTKEYS
    NET_TLS_AFTER=$(peer_port "$work/after.out")
    NET_TLS_STALL=$(peer_port "$work/stall.out")
    NET_TLS_LATE=$(peer_port "$work/late.out")
    NET_TLS_CUTKEYS=$(peer_port "$work/cutkeys.out")
}

if $tls && ! start_rev; then
    fail "\`openssl s_server -rev\` didn't start: $(head -3 "$work/rev.out")"
    tls=false
fi
if $tls && ! start_peers; then
    fail "tests/net/tls_peer.c didn't build or start: $(head -3 "$work/after.out" "$work/stall.out" "$work/late.out" "$work/cutkeys.out" 2>&1)"
    tls=false
fi

# What `connect.slop` loads as the system's certificates: a FIFO nobody writes to, which waits for good.
mkfifo "$work/cert-fifo"
for flavour in ${SLOPPY_NET_FLAVOURS:---sanitize --release}; do
    run_tests "$flavour" halves.slop 21
    NET_CERT_FIFO=$work/cert-fifo SSL_CERT_FILE=$work/cert-fifo SSL_CERT_DIR=/nonexistent run_tests "$flavour" connect.slop 5
    $unix && run_tests "$flavour" unix.slop 2
    $tls || continue
    if start_keys; then
        run_tests "$flavour" tls.slop 10
        : >"$work/keys_done"
        wait "$typing" 2>/dev/null
        exec 7>&-
        # Five connections a round, three rounds, to the server that reads late. Two of them closed without reading, which drops what the server sent unread rather
        # than have the system reset the connection under the end of what was written. The server says what it got of each once it has read it all.
        late_seen=$((late_seen + 15))
        within 20 late_heard "$late_seen"
        is "$flavour: the server that reads late got all of every write and the goodbye after it" "" "$(grep -v '^port \|^4000000 bytes and a goodbye$' "$work/late.out" | head -3)"
        # What the server that stalled counted, in its own words: the second write, which was refused, never reached it.
        check "$flavour: nothing of a write after one that stopped part-way reached the server" sh -c "grep -q '^a [0-9]* b 0 other 0\$' '$work/stall.out' && ! grep -q ' b [1-9]' '$work/stall.out'"
        sent=$(sed -n 's/^sent \([0-9]*\) lines$/\1/p' "$work/out")
        is "$flavour: the server got every line the writing half sent while the keys changed" "${sent:-none}" "$(grep -a -c '^c[0-9]*$' "$work/keys.out")"
        # Three of the changes asked the client to change its own keys, which OpenSSL does with the writing half's next write, after the reading half took the change
        # in. The last two are asked one after the other, so where the client is slow to write, one change answers both, as TLS allows.
        answered=$(keys_answered)
        check "$flavour: and the client changed its keys when it was asked: $answered times for 3" [ "$answered" -eq 2 -o "$answered" -eq 3 ]
        is "$flavour: of the server's four changes" 4 "$(grep -a -c '^>>> .*KeyUpdate' "$work/keys.out")"
    else
        fail "\`openssl s_server\` didn't start: $(head -3 "$work/keys.out")"
    fi
done

# Under ThreadSanitizer, which needs glibc, so a musl build has nothing to run this with. tests/net/races.slop cancels nothing, as it can't follow that.
if [ -z "${SLOPPY_NET_FLAVOURS:-}" ]; then
    if build/sloppy build --tsan -o "$work/races" tests/net/races.slop 2>"$work/build.err"; then
        TSAN_OPTIONS="halt_on_error=0 exitcode=66" timeout -k 5 600 "$work/races" >"$work/tsan.out" 2>"$work/tsan.err"
        code=$?
        if [ "$code" -ne 66 ] && ! grep -q "ThreadSanitizer:" "$work/tsan.err"; then
            pass "no races between the halves on different cores, as ThreadSanitizer sees them"
        else
            fail "ThreadSanitizer: exit code $code"
            head -40 "$work/tsan.err"
        fi
        is "and it did the work" "$(sed -n 's,^// expect: ,,p' tests/net/races.slop)" "$(grep -v 'over TLS' "$work/tsan.out")"
        $tls && is "over TLS too" "20000 lines back over TLS" "$(grep 'over TLS' "$work/tsan.out")"
    else
        echo "SKIPPED ThreadSanitizer isn't available here: $(head -1 "$work/build.err")"
    fi
fi

# A program that never splits a connection has none of this, in a build that drops what isn't used.
if build/sloppy build --release -g -o "$work/whole" tests/run/net.slop 2>"$work/build.err" && nm "$work/whole" >"$work/whole.nm" 2>/dev/null && grep -q sl_net_read "$work/whole.nm"; then
    check "a program that splits nothing has none of the halves' code" sh -c "! grep -q 'sl_net_half\|sl_net_split\|half_wait' '$work/whole.nm'"
else
    skip "what a program that splits nothing links: this build has no names to look for"
fi
finish_tests
