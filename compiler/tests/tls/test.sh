#!/usr/bin/env bash
# A server with TLS, seen by real clients: curl and openssl s_client, and client.c for what they won't do on purpose. It runs under ASan and UBSan, and any report
# from them fails it. The certificates are made here, in the build directory, and nothing keeps them.
set -u
guard_seconds=300
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
if ! pkg-config --exists openssl; then
    skip_all "tests/tls: pkg-config can't find OpenSSL"
fi
work=build/tls
rm -rf "$work"
mkdir -p "$work"
server=$work/server
client=$work/client
build/sloppy build --sanitize -o "$server" tests/tls/server.slop || exit 1
# shellcheck disable=SC2046
${SLOPPY_CC:-clang} -O1 -g -w -fsanitize=address,undefined tests/tls/client.c $(pkg-config --cflags --libs openssl) -o "$client" || exit 1

make_key() { openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout "$work/$1-key.pem" -out "$work/$1-cert.pem" -days 2 -subj /CN=localhost 2>/dev/null; }
make_key good
make_key other
cert=$work/good-cert.pem
key=$work/good-key.pem
# What the kernel's tls module, where it's loaded, has sent for TLS connections so far: see the key update below.
stat_of() { awk -v k="$1" '$1 == k { print $2 }' /proc/net/tls_stat 2>/dev/null; }
kernel_sent=$(stat_of TlsTxSw)

test_area="tls"

supervisor=
port=
server_env=() # what the next server started has in its environment
start() { # workers, how long a request has, how many connections, how long a stop can take
    : >"$work/out"
    : >"$work/err"
    env "${server_env[@]}" "$server" "$cert" "$key" "$1" "${2:-5000}" "${3:-4096}" "${4:-5000}" >"$work/out" 2>"$work/err" &
    supervisor=$!
    port=
    for _ in $(seq 1 500); do
        port=$(sed -n 's/^port //p' "$work/out")
        [ -n "$port" ] && break
        sleep 0.01
    done
    for _ in $(seq 1 500); do
        [ "$(curl -sk -m 2 "https://127.0.0.1:$port/hello" 2>/dev/null)" = "hello over TLS" ] && return
        sleep 0.01
    done
    echo "the server never answered"
}
is_gone() { ! kill -0 "$1" 2>/dev/null; }
within() { # seconds, then a command to keep trying
    local until_ms=$(($(date +%s%3N) + $1 * 1000))
    shift
    until "$@"; do
        [ "$(date +%s%3N)" -lt "$until_ms" ] || return 1
        sleep 0.01
    done
}
workers() { pgrep -P "$supervisor" 2>/dev/null; }
clean_up() {
    local pid
    [ -n "$supervisor" ] || return 0
    for pid in $(workers) $supervisor; do kill -KILL "$pid" 2>/dev/null; done
    wait "$supervisor" 2>/dev/null
    supervisor=
}
trap clean_up EXIT
open_fds() {
    if [ -d "/proc/$supervisor/fd" ]; then
        ls "/proc/$supervisor/fd" | wc -l
    else
        lsof -p "$supervisor" | wc -l
    fi
}
fds_back_to() { [ "$(open_fds)" -le "$1" ]; }
no_reports() { ! grep -q -E 'AddressSanitizer|LeakSanitizer|runtime error' "$work/err"; }
stop_cleanly() { # what to call it. SIGTERM, a clean exit and nothing from the sanitizers, which includes anything leaked.
    kill -TERM "$supervisor"
    wait "$supervisor"
    local got=$?
    supervisor=
    if [ "$got" -eq 0 ] && no_reports; then
        pass "$1"
    else
        fail "$1 (exit $got)"
        sed -n 1,40p "$work/err"
    fi
}
says() { # the text, then the program's words
    local want=$1
    shift
    case "$*" in *"$want"*) return 0 ;; esac
    return 1
}
get() { curl -sk -m 10 "https://127.0.0.1:$port$1"; }

plain_cache=$PWD/$work/plain-cache
plain_out=$work/plain
XDG_CACHE_HOME=$plain_cache build/sloppy build -o "$plain_out" tests/run/split_http || exit 1
linked_to_ssl() {
    if command -v ldd >/dev/null; then ldd "$1" | grep -q libssl; else otool -L "$1" | grep -q libssl; fi
}
check "a program that doesn't call tlsFiles isn't linked to OpenSSL" bash -c "! $(declare -f linked_to_ssl); ! linked_to_ssl $plain_out"
# goes with the C path: only it compiles these into the cache. What a strict build links is looked at below.
if find "$plain_cache" -name 'http_tls*' | grep -q .; then fail "a program that doesn't call tlsFiles doesn't build http_tls.c"; else pass "a program that doesn't call tlsFiles doesn't build http_tls.c"; fi
carried build/sloppy tests/run/split_http "$work/split_http.carries"
if [ -s "$work/split_http.carries" ] && ! grep -q sl_http_tls_load "$work/split_http.carries"; then pass "it has nothing that loads a certificate"; else fail "it has nothing that loads a certificate"; fi
if linked_to_ssl "$server"; then pass "a program that does is, which is what those two searches need to mean anything"; else fail "a program that calls tlsFiles is linked to OpenSSL"; fi

refused() { # what to call it, what it has to say, cert, key
    local said
    said=$(timeout 10 "$server" "$3" "$4" 1 5000 4096 5000 </dev/null 2>&1)
    local got=$?
    # 124 is a server that went on to serve, or a prompt for a password that nothing will answer.
    if [ "$got" -eq 1 ] && says "$2" "$said"; then pass "$1"; else fail "$1 (exit $got: $said)"; fi
}
printf 'this is not a certificate\n' >"$work/garbage.pem"
openssl pkey -in "$key" -aes256 -passout pass:secret -out "$work/encrypted-key.pem" 2>/dev/null
openssl genpkey -algorithm ed25519 -out "$work/ed25519-key.pem" 2>/dev/null
refused "a missing certificate is an error when binding, naming the file" "$work/missing.pem" "$work/missing.pem" "$key"
refused "a missing key is an error when binding, naming the file" "$work/missing.pem" "$cert" "$work/missing.pem"
refused "a missing file says why" "No such file" "$work/missing.pem" "$key"
refused "a key of another type than the certificate" "ed25519-key.pem" "$cert" "$work/ed25519-key.pem"
refused "a certificate that isn't one" "garbage.pem" "$work/garbage.pem" "$key"
refused "a key that isn't one" "garbage.pem" "$cert" "$work/garbage.pem"
refused "a key that belongs to another certificate" "other-key.pem" "$cert" "$work/other-key.pem"
refused "an encrypted key is an error, not a prompt on the terminal" "encrypted-key.pem" "$cert" "$work/encrypted-key.pem"
# OpenSSL only asks when there's a terminal to ask on, so this gives it one.
if [ "$(uname)" = Linux ] && command -v script >/dev/null; then
    said=$(timeout 10 script -qefc "$server $cert $work/encrypted-key.pem 1 5000 4096 5000" /dev/null </dev/null 2>&1)
    got=$?
    if [ "$got" -eq 1 ] && says "encrypted-key.pem" "$said"; then pass "not even with a terminal to ask on"; else fail "an encrypted key with a terminal to ask on (exit $got: $said)"; fi
fi
if said=$(build/sloppy run tests/tls/nul.slop 2>&1) && says "can't have a NUL" "$said"; then pass "a path with a NUL in it isn't cut short"; else fail "a path with a NUL in it isn't cut short: $said"; fi
if said=$(build/sloppy run tests/tls/long_path.slop 2>&1) && [ "$said" = "true true" ]; then pass "a long path cut short in a character is still text in what's wrong"; else fail "a long path cut short in a character is still text in what's wrong: $said"; fi

# Where the kernel's tls module isn't loaded, count.c plays a kernel that can take new keys, so this server offers it the keys, OpenSSL hands them to the BIO, and
# it's refused, as without the module. Refusing them once lost a request: see the key updates below.
if [ ! -r /proc/net/tls_stat ]; then
    ${SLOPPY_CC:-clang} -O2 -shared -fPIC tests/sendfile/count.c -o "$work/count.so" -ldl || exit 1
    printf 'TlsCurrTxSw 0\nTlsTxRekeyOk 0\n' >"$work/tls_stat-rekeys"
    server_env=(LD_PRELOAD="$work/count.so" SENDFILE_TLS_STAT="$work/tls_stat-rekeys")
fi
start 1
version() { curl -sk -m 10 -o /dev/null -w '%{http_version}' "$@" "https://127.0.0.1:$port/hello"; }
protocol() { # s_client's flags, and prints the version it agreed on
    printf 'GET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n' | timeout 10 openssl s_client -connect "127.0.0.1:$port" -ign_eof "$@" 2>/dev/null
}
check "curl gets an answer" test "$(get /hello)" = "hello over TLS"
said=$(protocol)
check "TLS 1.3 is what it prefers" says "New, TLSv1.3" "$said"
check "and the answer comes back over it" says "hello over TLS" "$said"
said=$(protocol -tls1_2)
check "TLS 1.2 works" says "New, TLSv1.2" "$said"
check "and answers" says "hello over TLS" "$said"
said=$(protocol -tls1_1 -cipher 'ALL:@SECLEVEL=0')
if says "hello over TLS" "$said"; then fail "TLS 1.1 is refused"; else pass "TLS 1.1 is refused"; fi
said=$(protocol -alpn h2,http/1.1)
check "of h2 and http/1.1 it picks http/1.1" says "ALPN protocol: http/1.1" "$said"
said=$(protocol -alpn h2)
if says "hello over TLS" "$said"; then fail "a client that only speaks h2 is told no"; else pass "a client that only speaks h2 is told no"; fi
said=$(protocol -servername nothing.example.com)
check "a name it doesn't know gets the only certificate there is" says "hello over TLS" "$said"
check "curl's offer of HTTP/2 still gets HTTP/1.1" test "$(version --http2)" = "1.1"
kept=$(curl -sk -m 10 -o /dev/null -o /dev/null -w '%{num_connects} ' "https://127.0.0.1:$port/hello" "https://127.0.0.1:$port/hello")
check "a second request reuses the connection" test "$kept" = "1 0 "
check "8 requests in one record get 8 answers" test "$("$client" "$port" one-record 8)" = "8 answers"
check "more of them than a connection answers in one turn" test "$("$client" "$port" one-record 40)" = "40 answers"
check "and in a record each, which reading ahead takes in together" test "$("$client" "$port" pipeline 40)" = "40 answers"
check "a request in the same packet as the end of the handshake" test "$(timeout 10 "$client" "$port" with-finished)" = "1 answers"
# With the kernel's tls module loaded, a kernel that can take new keys, whose tls_stat has a TlsTxRekeyOk line, has the keys for what the server sends and takes
# the new ones too. One that can't, as 6.12 can't, is never given any, so its tls_stat shows nothing sent through it since this began. Either way a key update
# is answered.
rekeyed=$(stat_of TlsTxRekeyOk)
check "a client asking for new keys on the way" test "$(timeout 10 "$client" "$port" key-update)" = "1 answers"
if ! pkg-config --atleast-version=3.2 openssl; then
    echo "[WARN] not checked: the kernel taking the new keys, as this is OpenSSL $(pkg-config --modversion openssl), and only 3.2 on offers it any: see lib/ktls.h"
elif [ -n "$rekeyed" ]; then
    check "and the kernel took them" test "$(stat_of TlsTxRekeyOk)" -gt "$rekeyed"
elif [ -n "$(stat_of TlsTxSw)" ]; then
    check "and the kernel, which can't take new keys, was never given any" test "$(stat_of TlsTxSw)" = "${kernel_sent:-0}"
fi
# Records of at most 4096 bytes, which a client can ask for, are something OpenSSL won't hand the kernel, so it gives up on that before the BIO is asked. It still
# mustn't try to hand the kernel the keys for what comes in at the key update, which loses the request that came with it.
check "a client asking for small records and then new keys on the way" test "$(timeout 10 "$client" "$port" key-update-small)" = "1 answers"
check "a client that says goodbye first is said goodbye to" test "$(timeout 10 "$client" "$port" say-goodbye)" = "close_notify"
check "another handshake on a connection is refused" test "$(timeout 20 "$client" "$port" renegotiate)" = "refused"

# Both larger than a record, and than what the socket holds at once.
head -c 4194304 /dev/urandom | base64 -w 0 >"$work/body"
curl -sk -m 30 --data-binary "@$work/body" -H 'Content-Type: text/plain' -o "$work/echoed" "https://127.0.0.1:$port/echo"
check "a body of about 5.6 MiB goes and comes back" cmp -s "$work/body" "$work/echoed"
# Linux can hold up to about 36 MiB for a client that isn't reading, so this is past that.
slowly=$(timeout 30 "$client" "$port" read-slowly '/big?bytes=50000000' | sed -n 's/ bytes$//p')
check "a response bigger than the socket holds, to a client that takes its time" test "${slowly:-0}" -gt 50000000
# A client taking 16 KiB each millisecond keeps the server's socket full to the end of an answer it asked for with `Connection: close`. Over kTLS the end of it
# was still in the kernel's tls layer when the server said it was done, and the FIN went ahead of it.
trickled=$(timeout 60 "$client" "$port" trickle '/big?bytes=8000000' | tr '\n' ' ')
case $trickled in
"close_notify "*) got=${trickled#close_notify } && got=${got%% *} ;;
*) got=0 ;;
esac
if [ "$got" -gt 8000000 ]; then pass "a client reading steadily to the end of a big answer gets all of it, then close_notify"; else fail "a client reading steadily to the end of a big answer: $trickled"; fi
check "a response of 3 MiB" test "$(get '/big?bytes=3000000' | wc -c)" -eq 3000000
check "a response of exactly one record, with its head, and one over" test "$(get '/big?bytes=16384' | wc -c)$(get '/big?bytes=16000' | wc -c)" = "1638416000"

raw() { # bytes to send, and prints what comes back before it's over
    exec 3<>"/dev/tcp/127.0.0.1/$port" || return 1
    printf '%b' "$1" >&3
    timeout 5 cat <&3 2>/dev/null
    exec 3<&- 3>&-
}
before=$(open_fds)
said=$(raw '\x16\x03\x01\x00\x05garbage and more garbage' | tr -d '\0')
check "a first record that's garbage doesn't stop it" test "$(get /hello)" = "hello over TLS"
said=$(raw '\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff' | tr -d '\0')
check "nor one that isn't even a record" test "$(get /hello)" = "hello over TLS"
said=$(raw 'GET /hello HTTP/1.1\r\nHost: x\r\n\r\n' | tr -d '\0')
if says "hello over TLS" "$said" || says "HTTP/1.1" "$said"; then fail "plain HTTP on this port gets no plain answer: $said"; else pass "plain HTTP on this port gets no plain answer"; fi
check "and doesn't stop it" test "$(get /hello)" = "hello over TLS"
"$client" "$port" half-record >/dev/null
check "a client that leaves in the middle of a record is cleaned up after" within 3 fds_back_to "$before"
check "and doesn't stop it" test "$(get /hello)" = "hello over TLS"
stop_cleanly "all of that left nothing behind"
server_env=()

start 1 300
before=$(open_fds)
started=$(date +%s%3N)
said=$(raw '' | tr -d '\0')
took=$(($(date +%s%3N) - started))
if [ "$took" -lt 3000 ] && [ -z "$said" ]; then pass "a client that says nothing is let go when its time is up"; else fail "a client that says nothing took $took ms: $said"; fi
started=$(date +%s%3N)
said=$(timeout 5 "$client" "$port" hello-then-stall)
took=$(($(date +%s%3N) - started))
if [ "$said" = "server hung up" ] && [ "$took" -lt 3000 ]; then pass "so is one that stops halfway through the handshake"; else fail "stopping halfway through the handshake took $took ms: $said"; fi
got=$(timeout 30 "$client" "$port" stall-reading '/big?bytes=50000000' 4 | sed -n 's/ bytes$//p')
if [ "${got:-50000000}" -lt 50000000 ]; then pass "one that won't read its answer is let go, before it's all been sent"; else fail "one that won't read its answer got ${got:-nothing}"; fi
check "and that's the last of it" within 2 fds_back_to "$before"
"$client" "$port" half-record-hold 3 &
stalled=$!
sleep 0.1
check "one that stops halfway through a record is let go too" within 2 fds_back_to "$before"
check "and it was still there as well" kill -0 "$stalled"
wait "$stalled"
check "and nothing's stuck" test "$(get /hello)" = "hello over TLS"
stop_cleanly "ending those left nothing behind"

start 1 1000 2
before=$(open_fds)
exec 4<>"/dev/tcp/127.0.0.1/$port" 5<>"/dev/tcp/127.0.0.1/$port"
sleep 0.2
over=$(raw '' | tr -d '\0')
check "handshakes count towards maxConnections, and past it there's no plain 503" test -z "$over"
if get /hello >/dev/null; then fail "past maxConnections, a client doesn't get through"; else pass "past maxConnections, a client doesn't get through"; fi
exec 4<&- 5<&-
check "once they've gone there's room again" within 3 test "$(get /hello)" = "hello over TLS"
stop_cleanly "turning connections away left nothing behind"

start 1 5000 4096 3000
"$client" "$port" wait-for-goodbye >"$work/idle" &
idle=$!
curl -sk -m 10 "https://127.0.0.1:$port/slow" >"$work/slow" &
slow=$!
exec 4<>"/dev/tcp/127.0.0.1/$port"
within 3 test -s "$work/idle"
sleep 0.2
started=$(date +%s%3N)
stop_cleanly "stopping with a request running, one idle and one in its handshake is a clean exit"
took=$(($(date +%s%3N) - started))
exec 4<&-
wait "$idle"
wait "$slow"
check "the idle one is told with a close_notify" test "$(sed -n 2p "$work/idle")" = "close_notify"
check "the request that was running gets its whole answer" test "$(cat "$work/slow")" = "slow but done"
if [ "$took" -lt 2500 ]; then pass "and none of them holds it up"; else fail "stopping took $took ms"; fi

start 1 5000 4096 5000
said=$("$client" "$port" ask-to-close | head -n 1)
check "a response followed by closing says close_notify" test "$said" = "close_notify"
stop_cleanly "that left nothing behind"

ask_pid() { # s_client's flags, and prints what it said
    printf 'GET /pid HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n' | timeout 10 openssl s_client -connect "127.0.0.1:$port" -ign_eof "$@" 2>/dev/null
}
# Connects until another worker answers, resuming each time. So each of these has been handed to a process other than the one that made the session.
resumes_elsewhere() { # the protocol's flag and its name
    local said first pid
    said=$(ask_pid "$1" -sess_out "$work/session")
    says "New, $2" "$said" || return 1
    first=$(printf '%s\n' "$said" | sed -n 's/^pid //p')
    [ -n "$first" ] || return 1
    for _ in $(seq 1 60); do
        said=$(ask_pid "$1" -sess_in "$work/session")
        says "Reused, $2" "$said" || return 1
        pid=$(printf '%s\n' "$said" | sed -n 's/^pid //p')
        [ -n "$pid" ] && [ "$pid" != "$first" ] && return 0
    done
    return 1
}
start 4
check "a TLS 1.3 session is resumed by another worker" resumes_elsewhere -tls1_3 TLSv1.3
check "and a TLS 1.2 one" resumes_elsewhere -tls1_2 TLSv1.2
kill -TERM "$supervisor"
wait "$supervisor"
check "workers with TLS stop cleanly" test "$?" -eq 0
supervisor=
check "with nothing from the sanitizers" no_reports

# Without this the two above could just be testing that s_client says `Reused`. Another run of the program has other keys.
start 1
said=$(ask_pid -tls1_3 -sess_out "$work/session")
stop_cleanly "the first of two runs"
start 1
said=$(ask_pid -tls1_3 -sess_in "$work/session")
check "a session from another run of the program isn't resumed" says "New, TLSv1.3" "$said"
stop_cleanly "the second"

if [ "$failures" -gt 0 ]; then
    echo "FAILED tests/tls: $failures"
    exit 1
fi
