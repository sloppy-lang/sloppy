#!/usr/bin/env bash
# `import std/fetch` against the language's own server and a hostile one, on loopback only. All of `client.slop` runs under ASan and UBSan with leak checks, and again in `--release`,
# as ASan bypasses the free lists, with the language's own leak check. Its parser is also fuzzed on its own. The certificates are made here, in the build directory, and nothing keeps them.
# FETCH_ONLY=upload runs only the part for request bodies that are sent as they're read or made, both ways at once with their answers too, which is what a change
# to that needs while it's being made. FETCH_ONLY=h2 runs only client2.slop under the sanitizers, against hostile2.
#
# Most of the time here is waiting on purpose, for limits to run out, and not work, so each program's pass runs alongside the others, each in a lane of its own with
# its own servers and directory: a server that counts what it was sent is counted by one pass only. A lane says what it found when all of them are done.
set -u
guard_seconds=900
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
if ! pkg-config --exists openssl; then
    skip_all "tests/fetch: pkg-config can't find OpenSSL"
fi
work=$PWD/build/fetch
rm -rf "$work"
mkdir -p "$work"
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$PWD/build/xdg}
cc=${SLOPPY_CC:-clang}
only=${FETCH_ONLY:-}
# When checking what a bug does, as one run is enough to notice, and there are a lot of them.
one_run=${SLOPPY_FETCH_ONE_RUN:-}
test_area="fetch"

builds=()
build() { # what it makes, then the command that makes it, in the background
    local out=$1
    shift
    "$@" >"$work/${out##*/}.build" 2>&1 &
    builds+=("$!:$out")
}
built() { # waits for every build, and stops here if one failed
    local each bad=0
    for each in "${builds[@]}"; do
        if ! wait "${each%%:*}"; then
            echo "FAILED tests/fetch: building ${each#*:}:"
            each=${each#*:}
            tail -30 "$work/${each##*/}.build"
            bad=1
        fi
    done
    builds=()
    [ "$bad" -eq 0 ] || exit 1
}
# shellcheck disable=SC2086
build "$work/hostile" $cc -O1 -g -w -pthread tests/fetch/hostile.c $(pkg-config --cflags --libs openssl) -o "$work/hostile"
# shellcheck disable=SC2086
build "$work/hostile2" $cc -O1 -g -w -pthread -Ilib tests/fetch/hostile2.c lib/h2.c lib/hpack.c $(pkg-config --cflags --libs openssl) -o "$work/hostile2"
if [ "$only" = h2 ]; then
    build "$work/client2" build/sloppy build --sanitize -o "$work/client2" tests/fetch/client2.slop
elif [ "$only" = upload ]; then
    build "$work/upload" build/sloppy build --sanitize -o "$work/upload" tests/fetch/upload.slop
    build "$work/duplex" build/sloppy build --sanitize -o "$work/duplex" tests/fetch/duplex.slop
    build "$work/upload-release" build/sloppy build --release -o "$work/upload-release" tests/fetch/upload.slop
    [ -n "$one_run" ] || build "$work/duplex-release" build/sloppy build --release -o "$work/duplex-release" tests/fetch/duplex.slop
else
    # shellcheck disable=SC2086
    build "$work/fuzz" $cc -O1 -g -w -std=gnu11 -D_GNU_SOURCE -fsanitize=address,undefined -pthread -Ilib -Iruntime tests/fetch/fuzz.c lib/fetch.c runtime/tasks.c runtime/sloppy.c -lm -o "$work/fuzz"
    # shellcheck disable=SC2086
    build "$work/h2" $cc -O1 -g -w -std=gnu11 -D_GNU_SOURCE -fsanitize=address,undefined -Ilib tests/fetch/h2.c lib/hpack.c lib/h2.c -o "$work/h2"
    for program in client2 server client upload duplex forked; do
        build "$work/$program" build/sloppy build --sanitize -o "$work/$program" "tests/fetch/$program.slop"
    done
    # The release build of upload.slop is also what sends 2 GiB, and what has its streamed bodies looked for, so it's built even for one run.
    build "$work/upload-release" build/sloppy build --release -o "$work/upload-release" tests/fetch/upload.slop
    if [ -z "$one_run" ]; then
        for program in client2 client duplex; do
            build "$work/$program-release" build/sloppy build --release -o "$work/$program-release" "tests/fetch/$program.slop"
        done
    fi
fi

# As tests/tls makes them, each with a name in it that says where it's good.
make_cert() { # a name, and what it's good for, or nothing for a certificate with only a subject
    local extra=()
    [ -z "$2" ] || extra=(-addext "subjectAltName=$2")
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout "$work/$1-key.pem" -out "$work/$1-cert.pem" -days 2 -subj /CN=localhost "${extra[@]}" 2>/dev/null
}
make_cert good "DNS:localhost,IP:127.0.0.1"
make_cert wrong "DNS:elsewhere.example,IP:127.0.0.2"
make_cert nonames ""
make_cert other "DNS:localhost,IP:127.0.0.1"
printf 'this is not a certificate\n' >"$work/garbage.pem"
mkfifo "$work/fifo.pem"
head -c 300000 /dev/urandom >"$work/upload-small"
head -c 600000 /dev/urandom >"$work/upload-window"
# 64 MiB that's mostly a hole, which is more than a socket's buffers hold however they're set.
head -c 70000 /dev/urandom >"$work/upload-big"
truncate -s $((67108864 - 4321)) "$work/upload-big"
head -c 4321 /dev/urandom >>"$work/upload-big"
built
"$work/hostile" make-expired "$work/expired-cert.pem" "$work/expired-key.pem" "DNS:localhost,IP:127.0.0.1" || exit 1

started=()
clean_up() {
    local pid
    for pid in "${started[@]+"${started[@]}"}"; do kill -KILL "$pid" 2>/dev/null; done
}
trap clean_up EXIT

start() { # a file for what it prints, then what to run, and it isn't back until it's said its port
    local out=$1
    shift
    "$@" >"$out" 2>"$out.err" &
    started+=($!)
    last=$!
    wait_for '^port ' "$out" || {
        echo "FAILED tests/fetch: $1 never said its port"
        cat "$out.err"
        exit 1
    }
}
wait_for() { # a pattern, and a file a server writes it to: for five seconds at most
    local _
    for _ in $(seq 1 500); do
        grep -q "$1" "$2" && return 0
        sleep 0.01
    done
    return 1
}
port_in() { sed -n "s/^$2 //p" "$1"; }
no_reports() { ! grep -q -E 'AddressSanitizer|LeakSanitizer|runtime error' "$1"; }

# A directory for one lane, with what every lane reads linked into it, as upload.slop writes a file of its own beside them.
lane_dir() {
    local here=$work/lane-$1 file
    mkdir -p "$here"
    for file in "$work"/*.pem "$work"/upload-small "$work"/upload-window "$work"/upload-big; do
        [ -p "$file" ] && mkfifo "$here/${file##*/}" && continue
        ln "$file" "$here/"
    done
    echo "$here"
}
lanes=()
lane() { # a name, then what to run in it, alongside the other lanes
    local name=$1
    shift
    (
        started=()
        trap clean_up EXIT
        failures=0
        "$@"
        echo "$failures" >"$work/$name.failures"
    ) >"$work/$name.lane" 2>&1 &
    lanes+=("$!:$name")
}
lanes_done() { # waits for each lane, then says what each found, in the order they were started
    local each name
    for each in "${lanes[@]}"; do wait "${each%%:*}"; done
    for each in "${lanes[@]}"; do
        name=${each#*:}
        cat "$work/$name.lane"
        if [ -s "$work/$name.failures" ]; then
            failures=$((failures + $(cat "$work/$name.failures")))
        else
            echo "FAILED tests/fetch: the lane for $name stopped before its end"
            failures=$((failures + 1))
        fi
    done
    lanes=()
}

run_all() { # what to call it, then what to run
    local what=$1 from=$SECONDS got
    shift
    "$@" all "${places[@]}" >"$work/$what.out" 2>"$work/$what.err"
    got=$?
    grep -E '^(FAILED|seen: )' "$work/$what.out" | head -60
    if [ "$got" -eq 0 ] && no_reports "$work/$what.err"; then
        pass "$what: $(tail -1 "$work/$what.out"), in $((SECONDS - from)) s, with nothing leaked"
    else
        fail "$what: exit $got: $(tail -1 "$work/$what.out")"
        sed -n 1,60p "$work/$what.err"
    fi
}
leak_checked() { # run_all with the language's own leak check, for a release build, which ASan doesn't see into
    SLOPPY_CHECK_LEAKS=1 run_all "$@"
}

# What a program links, and what stays out of a program that doesn't reach it.
linked() {
    "$work/fuzz" "${SLOPPY_FETCH_FUZZ:-200000}" >"$work/fuzz.out" 2>&1 && pass "$(cat "$work/fuzz.out")" || {
        fail "the parser, fuzzed"
        tail -30 "$work/fuzz.out"
    }

    # HPACK and HTTP/2's frames, against what their RFCs say and then fuzzed. SLOPPY_H2_FUZZ=5000000 is a longer run, of a few minutes.
    "$work/h2" "${SLOPPY_H2_FUZZ:-50000}" >"$work/h2.out" 2>&1 && pass "$(tail -1 "$work/h2.out")" || {
        fail "HPACK and HTTP/2's frames"
        tail -30 "$work/h2.out"
    }

    linked_to_ssl() { ldd "$1" | grep -q libssl; }
    local plain_cache=$work/plain-cache server_cache=$work/server-cache
    XDG_CACHE_HOME=$plain_cache build/sloppy build -o "$work/plain" tests/image/fetch_plain.slop || exit 1
    if linked_to_ssl "$work/plain"; then fail "an http:// client links OpenSSL"; else pass "an http:// client doesn't link OpenSSL"; fi
    # goes with the C path: only it compiles these into the cache. What a strict build links is looked at below.
    if find "$plain_cache" -name 'fetch_tls*' | grep -q .; then fail "an http:// client builds fetch_tls.c"; else pass "an http:// client doesn't build fetch_tls.c"; fi
    # goes with the C path: only it compiles these into the cache. What a strict build links is looked at below.
    if find "$plain_cache" -name 'fetch_h2*' -o -name 'hpack*' -o -name 'h2.*' | grep -q .; then fail "an http:// client builds HTTP/2"; else pass "an http:// client doesn't build HTTP/2, or HPACK"; fi
    if nm "$work/plain" 2>/dev/null | grep -q -E 'hpack_|h2_next_frame'; then fail "an http:// client has HTTP/2 in it"; else pass "and has none of it in it"; fi
    if nm "$work/client" 2>/dev/null | grep -q hpack_decode; then pass "a program that says what it trusts has HTTP/2"; else fail "a program that says what it trusts has HTTP/2"; fi
    local carries=$work/fetch_plain.carries
    carried build/sloppy tests/image/fetch_plain.slop "$carries" || fail "an http:// client doesn't build in --release -g: $(head -3 "$carries.err")"
    if [ -s "$carries" ] && ! grep -q sl_fetch_tls_config "$carries"; then pass "an http:// client has nothing of certificates"; else fail "an http:// client has something of certificates"; fi
    if [ -s "$carries" ] && ! grep -q 'sl_log' "$carries"; then pass "a client doesn't pull in \`log\`"; else fail "a client pulls in \`log\`"; fi
    if [ -s "$carries" ] && ! grep -q 'sl_gzip_' "$carries"; then pass "a client that doesn't ask for gzip doesn't carry it"; else fail "an http:// client carries gzip"; fi
    if [ -s "$carries" ] && ! grep -q 'exchangeFollowing' "$carries"; then pass "a client that doesn't ask to follow redirects doesn't carry them"; else fail "an http:// client carries redirects"; fi
    if linked_to_ssl "$work/client"; then pass "a program that says what it trusts does link OpenSSL, which is what those need to mean anything"; else fail "a program that says what it trusts is linked to OpenSSL"; fi
    XDG_CACHE_HOME=$server_cache build/sloppy build -o "$work/plain-server" tests/image/plain.slop || exit 1
    # goes with the C path: only it compiles these into the cache. What a strict build links is looked at below.
    if find "$server_cache" -name 'fetch*' | grep -q .; then fail "a plain server builds the client"; else pass "a plain server doesn't build the client"; fi
    carried build/sloppy tests/image/plain.slop "$work/plain-server.carries"
    if [ -s "$work/plain-server.carries" ] && ! grep -q sl_fetch "$work/plain-server.carries"; then pass "a plain server has nothing of the client"; else fail "a plain server has something of the client"; fi
    # Nor does a client that only sends what's in memory carry what sends a file or pieces.
    # It has none of their functions, and in a release build, where what nothing reaches is left out, neither of their own messages is there.
    if [ -s "$carries" ] && ! grep -q -E 'sl_fetch_begin|sl_fetch_add_file|sl_fetch_pieces' "$carries"; then pass "a client with bodies in memory has none of what streams them"; else fail "a client with bodies in memory has what streams them"; fi
    XDG_CACHE_HOME=$plain_cache build/sloppy build --release -o "$work/plain-release" tests/image/fetch_plain.slop || exit 1
    if LC_ALL=C grep -qa -e 'got shorter while it was being sent' -e 'a body made in pieces is' "$work/plain-release"; then fail "a client with bodies in memory has streamed ones in it"; else pass "and in release it has none of what sends them"; fi
}

# The language's own server and hostile.c, with and without TLS, and with certificates that are wrong in each way.
friendly_and_hostile() { # the lane's directory
    local here=$1
    start "$here/friendly.out" "$work/server" "$here/good-cert.pem" "$here/good-key.pem"
    server_pid=$last
    wait_for '^tls ' "$here/friendly.out"
    start "$here/hostile.out" "$work/hostile"
    start "$here/good.out" "$work/hostile" "$here/good-cert.pem" "$here/good-key.pem"
    start "$here/wrong.out" "$work/hostile" "$here/wrong-cert.pem" "$here/wrong-key.pem"
    start "$here/expired.out" "$work/hostile" "$here/expired-cert.pem" "$here/expired-key.pem"
    start "$here/nonames.out" "$work/hostile" "$here/nonames-cert.pem" "$here/nonames-key.pem"
    places=(
        "$(port_in "$here/friendly.out" port)"
        "$(port_in "$here/friendly.out" tls)"
        "$(port_in "$here/hostile.out" port)"
        "$(port_in "$here/hostile.out" blackhole)"
        "$(port_in "$here/good.out" port)"
        "$(port_in "$here/wrong.out" port)"
        "$(port_in "$here/expired.out" port)"
        "$(port_in "$here/nonames.out" port)"
        "$here"
    )
}
server_stops() { # what to call the pass the server was in
    kill -TERM "$server_pid"
    wait "$server_pid"
    local got=$?
    if [ "$got" -eq 0 ] && no_reports "$here/friendly.out.err"; then pass "the server stops cleanly after all that$1"; else
        fail "the server (exit $got)$1"
        sed -n 1,30p "$here/friendly.out.err"
    fi
}

# How long other tasks waited during "a socket that's never empty", not counting the time the thread was waiting for a CPU, on 2026-11-11 with other suites
# running: 63 to 163 ms under the sanitizers and 4 to 9 in release, and with `sl_yield` taken out of fetch, 365 to 1441 and 142 to 450. Counted in wall time, as
# it was, how busy the machine was counted as well, and the limits were 700 and 100. That socket's body is read as it comes and not kept, as keeping 800 MB
# whole under the sanitizers is a 240 ms copy by their allocator, which went past the limit by itself once the machine was short of memory.
client_sanitized() {
    here=$(lane_dir client)
    friendly_and_hostile "$here"
    FETCH_HOLD_LIMIT_MS=300 run_all "under the sanitizers" "$work/client"

    said=$(SSL_CERT_FILE=$here/good-cert.pem SSL_CERT_DIR=/nonexistent "$work/client" system-ok "https://localhost:${places[4]}/ok" 2>&1)
    if [ "$said" = "200 hi" ]; then pass "the system's certificates, which are the ones it says they are"; else fail "the system's certificates: $said"; fi
    said=$(SSL_CERT_FILE=/nonexistent SSL_CERT_DIR=/nonexistent "$work/client" system-none "https://localhost:${places[4]}/ok" 2>&1)
    case $said in
    *"no certificates"*) pass "an image with none says so" ;;
    *) fail "an image with none: $said" ;;
    esac
    said=$(SSL_CERT_FILE=$here/other-cert.pem SSL_CERT_DIR=/nonexistent "$work/client" system-none "https://localhost:${places[4]}/ok" 2>&1)
    case $said in
    *TlsFailed* | *"TLS with"*) pass "the system's certificates don't include a server that isn't in them" ;;
    *) fail "the system's certificates and a server that isn't in them: $said" ;;
    esac

    # A client whose connections were made before a server forks, and each worker has to make its own.
    start "$here/forked.out" "$work/forked" "$(port_in "$here/friendly.out" port)"
    local forked_pid=$last forked_port wrong_answers=0 got
    forked_port=$(port_in "$here/forked.out" port)
    for _ in $(seq 1 40); do
        [ "$(curl -s -m 5 "http://127.0.0.1:$forked_port/")" = "hello" ] || wrong_answers=$((wrong_answers + 1))
    done
    if [ "$wrong_answers" -eq 0 ]; then pass "with workers, what a parent kept isn't shared"; else fail "with workers: $wrong_answers wrong answers"; fi
    kill -TERM "$forked_pid"
    wait "$forked_pid"
    got=$?
    if [ "$got" -eq 0 ] && no_reports "$here/forked.out.err"; then pass "and they stop cleanly"; else
        fail "those workers (exit $got)"
        sed -n 1,30p "$here/forked.out.err"
    fi
    server_stops ""
}
client_release() {
    here=$(lane_dir client-release)
    friendly_and_hostile "$here"
    FETCH_HOLD_LIMIT_MS=100 leak_checked "in release" "$work/client-release"
    server_stops ", in release"
}

# HTTP/2, against a server that speaks it and is wrong on purpose, with the HTTP/1.1 one over TLS for a server that doesn't offer it. Its ports in the order
# client2.slop takes them. Its waiting for a stream is one part and the rest another, each in a lane of its own, as each is about half of its time.
h2() { # the build, what to call it, how to run it, and which part
    here=$(lane_dir "${1##*/}-$4")
    start "$here/good.out" "$work/hostile" "$here/good-cert.pem" "$here/good-key.pem"
    start "$here/hostile2.out" "$work/hostile2" "$here/good-cert.pem" "$here/good-key.pem"
    wait_for '^both ' "$here/hostile2.out"
    places=(
        "$(port_in "$here/hostile2.out" port)"
        "$(port_in "$here/hostile2.out" few)"
        "$(port_in "$here/hostile2.out" noack)"
        "$(port_in "$here/hostile2.out" nosettings)"
        "$(port_in "$here/hostile2.out" silent)"
        "$(port_in "$here/good.out" port)"
        "$(port_in "$here/hostile2.out" wide)"
        "$(port_in "$here/hostile2.out" none)"
        "$(port_in "$here/hostile2.out" stallfirst)"
        "$(port_in "$here/hostile2.out" both)"
        "$(port_in "$here/hostile2.out" control)"
        "$here"
    )
    CLIENT2_PART=$4 "$3" "$2" "$1"
}
h2_lanes() { # the build, what to call its pass, and how to run it
    lane "${1##*/}-waiting" h2 "$1" "$2, waiting for a stream" "$3" waiting
    lane "${1##*/}-others" h2 "$1" "$2, the rest" "$3" others
}

# Request bodies that are sent as they're read or made: `fetch.fromFile` and `fetch.fromPieces`, in upload.slop. Over HTTP/1.1 it's against upload.py, with and without
# TLS, which reads a body strictly and never keeps it, and over HTTP/2 against hostile2.
uploads() { # the build, what to call it, and how to run it
    here=$(lane_dir "${1##*/}")
    start "$here/hostile2.out" "$work/hostile2" "$here/good-cert.pem" "$here/good-key.pem"
    wait_for '^both ' "$here/hostile2.out"
    start "$here/upload-server.out" python3 -I tests/fetch/upload.py "$here/good-cert.pem" "$here/good-key.pem"
    wait_for '^tls ' "$here/upload-server.out"
    places=("$(port_in "$here/upload-server.out" port)" "$(port_in "$here/upload-server.out" tls)" "$(port_in "$here/hostile2.out" port)" "$(port_in "$here/hostile2.out" wide)" "$here")
    "$3" "$2" "$1"
    if [ -s "$here/upload-server.out.err" ]; then
        fail "$2: the server that reads them had something to say:"
        head -20 "$here/upload-server.out.err"
    fi
}

# Twelve at once against tests/multipart/h2check.py, which counts what it's sent against the windows it gave.
upload_windows() { # which build these are of, the client, and `streams` if it's each stream's window that's narrow and not the connection's
    local out=$work/h2check-$1${3:+-$3}.out
    # shellcheck disable=SC2086
    python3 -I tests/multipart/h2check.py "$work/good-cert.pem" "$work/good-key.pem" ${3:-} >"$out" 2>/dev/null &
    local checker=$! port='' got wanted n through='' past="the connection's window" counted='' share
    if [ -n "${3:-}" ]; then
        through=", through narrow streams"
        past="a stream's window, or the connection's"
        counted=", 0 frames past a stream's"
    fi
    started+=("$checker")
    wait_for '^port ' "$out"
    port=$(sed -n 's/^port //p' "$out")
    got=$("$2" many "https://localhost:$port/up" "$work/upload-window" "$work/good-cert.pem" 4 2>&1)
    wanted="first: 200 ok"
    for n in $(seq 0 11); do wanted="$wanted"$'\n'"upload $n: 200 ok"; done
    is "$1: four files and eight bodies made in pieces, at once over HTTP/2, are all answered$through" "$wanted" "$got"
    wait_for streams "$out"
    kill "$checker" 2>/dev/null
    wait "$checker" 2>/dev/null
    is "$1: and nothing was sent past $past" "13 streams, $((12 * 600000 + 3)) bytes of DATA, lowest window 0 or more, 0 frames past it$counted" "$(grep streams "$out")"
    # The twelve share the room as it comes back, so none waits much longer than the rest: taking it one after another, the first would end after about a
    # twelfth of it all, and sharing it, after nearly all of it.
    share=$(sed -n 's/^the first large body ended after \([0-9]*\)% of the DATA$/\1/p' "$out")
    if [ "${share:-0}" -ge 70 ]; then pass "$1: and they shared the room$through, as the first of them ended after $share% of it all"; else fail "$1: the first of them ended after ${share:-?}% of it all$through, so they didn't share the room"; fi
}
windows() { # which build, and the client
    upload_windows "$1" "$2"
    upload_windows "$1" "$2" streams
}

# Pieces up and the answer read as they go, both at once over HTTP/2: duplex.slop against a server of its own, with TLS and without, and hostile2's `/echo-live`.
duplex() { # the build, what to call it, and how to run it
    here=$(lane_dir "${1##*/}")
    start "$here/hostile2.out" "$work/hostile2" "$here/good-cert.pem" "$here/good-key.pem"
    wait_for '^both ' "$here/hostile2.out"
    places=("$(port_in "$here/hostile2.out" port)" "$here")
    "$3" "$2" "$1"
}

# A file of over 2 GiB by each way, in `--release` only, as the sanitizers would take minutes over it, with how much memory the client ever had.
huge() {
    here=$(lane_dir huge)
    start "$here/hostile2.out" "$work/hostile2" "$here/good-cert.pem" "$here/good-key.pem"
    wait_for '^both ' "$here/hostile2.out"
    start "$here/upload-server.out" python3 -I tests/fetch/upload.py "$here/good-cert.pem" "$here/good-key.pem"
    wait_for '^tls ' "$here/upload-server.out"
    local sum size said peak name url protocol
    head -c 70000 /dev/urandom >"$here/upload-huge"
    truncate -s $((2200 * 1048576 + 12345)) "$here/upload-huge"
    head -c 4321 /dev/urandom >>"$here/upload-huge"
    sum=$(sha256sum "$here/upload-huge" | cut -d' ' -f1)
    size=$(stat -c %s "$here/upload-huge")
    for name in plain TLS HTTP/2; do
        case $name in
        plain) url="http://127.0.0.1:$(port_in "$here/upload-server.out" port)/count" protocol=HTTP/1.1 ;;
        TLS) url="https://localhost:$(port_in "$here/upload-server.out" tls)/count" protocol=HTTP/1.1 ;;
        *) url="https://localhost:$(port_in "$here/hostile2.out" port)/echo-hash" protocol=HTTP/2 ;;
        esac
        said=$(timeout -k 5 300 "$work/upload-release" big "$url" "$here/upload-huge" "$here/good-cert.pem" 2>&1)
        is "$name: a file of 2.1 GiB from its path arrives as sha256sum has it" "200 $size $sum length $protocol" "$(echo "$said" | head -1)"
        peak=$(echo "$said" | sed -n 's/^peak //p')
        if [ "${peak:-0}" -gt 0 ] 2>/dev/null && [ "$peak" -lt 40000 ]; then pass "$name: and the client never had more than $peak kB"; else fail "$name: sending a file of 2.1 GiB took ${peak:-?} kB"; fi
    done
    rm -f "$here/upload-huge"
}

# What's about a request's time, as `sim test`s on a clock of their own: it runs out at the moment it should, however busy the machine is, and none of it is waited
# for. The limit is for building it under the sanitizers on a busy machine, as each of the 100 seeds waits out seconds.
simulated() {
    here=$(lane_dir sim)
    local from=$SECONDS code
    FETCH_SIM_DIR=$here build/sloppy test --sanitize tests/fetch/sim.slop >"$work/sim.out" 2>"$work/sim.err"
    code=$?
    grep -v -E '^(ok |[0-9]+ passed)' "$work/sim.out" | head -60
    is "simulated: what's about a request's time, on 100 seeds over each transport" "5 passed, 0 failed" "$(tail -1 "$work/sim.out")"
    is "simulated: with nothing for a sanitizer to say" "0 " "$code $(head -c 2000 "$work/sim.err")"
    if [ $((SECONDS - from)) -lt 120 ]; then pass "simulated: and none of that waiting was real, as it took $((SECONDS - from)) s"; else fail "simulated: 100 seeds took $((SECONDS - from)) s"; fi
    local said
    said=$(build/sloppy test --seeds 1 tests/fetch/sim_name.slop 2>&1)
    case $said in
    *"can only wait on a socket of its own"*) pass "simulated: a name to look up is still refused" ;;
    *) fail "simulated: a name to look up: $said" ;;
    esac
}

streamed_lanes() {
    lane sim simulated
    if ! command -v python3 >/dev/null; then
        skip "streamed request bodies: there's no python3 for the server that reads them"
        return
    fi
    # What a client with bodies in memory is checked not to have.
    if LC_ALL=C grep -qa 'got shorter while it was being sent' "$work/upload-release" && LC_ALL=C grep -qa 'a body made in pieces is' "$work/upload-release"; then pass "a program that sends streamed bodies has what sends them"; else fail "a program that sends streamed bodies should have what sends them in it"; fi
    lane upload uploads "$work/upload" "streamed bodies under the sanitizers" run_all
    [ -n "$one_run" ] || lane upload-release uploads "$work/upload-release" "streamed bodies in release" leak_checked
    lane windows windows sanitized "$work/upload"
    [ -n "$one_run" ] || lane windows-release windows release "$work/upload-release"
    lane duplex duplex "$work/duplex" "both ways under the sanitizers" leak_checked
    [ -n "$one_run" ] || lane duplex-release duplex "$work/duplex-release" "both ways in release" leak_checked
    if [ "${FETCH_BIG:-1}" = 0 ] || [ -n "$one_run" ]; then
        skip "a file of 2.1 GiB by each way: FETCH_BIG=0 or SLOPPY_FETCH_ONE_RUN leaves it out"
    else
        lane huge huge
    fi
}

if [ "$only" = h2 ]; then
    h2_lanes "$work/client2" "h2 under the sanitizers" run_all
elif [ "$only" = upload ]; then
    streamed_lanes
else
    lane linked linked
    lane client client_sanitized
    [ -n "$one_run" ] || lane client-release client_release
    h2_lanes "$work/client2" "h2 under the sanitizers" run_all
    [ -n "$one_run" ] || h2_lanes "$work/client2-release" "h2 in release" leak_checked
    streamed_lanes
fi
lanes_done

if [ "$failures" -gt 0 ]; then
    echo "FAILED tests/fetch: $failures"
    exit 1
fi
