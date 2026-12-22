#!/usr/bin/env bash
# `import std/mail` against fake_smtp.py, a server that does what each test asks of it: STARTTLS and TLS from the start with a certificate made here, logins, refusals,
# replies of several lines, servers that break off, and what a reader's parser makes of each message. The tests run under ASan and UBSan, and once in `--release`,
# as ASan bypasses the free lists. Mailpit, a real server, is test_mail.sh's, outside this suite.
set -u
guard_seconds=600
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
if ! pkg-config --exists openssl; then
    skip_all "tests/mail: pkg-config can't find OpenSSL"
fi
if ! command -v python3 >/dev/null; then
    skip_all "tests/mail: there's no python3 for the fake server"
fi
work=$PWD/build/mail
rm -rf "$work"
mkdir -p "$work"
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$PWD/build/xdg}
export SLOPPY_CHECK_LEAKS=1
test_area="mail"

# Only `localhost` is in it, so connecting to 127.0.0.1 has to fail on the name.
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout "$work/key.pem" -out "$work/cert.pem" -days 2 -subj /CN=localhost \
    -addext "subjectAltName=DNS:localhost" 2>/dev/null || exit 1

server=
clean_up() {
    [ -n "$server" ] && kill "$server" 2>/dev/null
    [ -n "$server" ] && wait "$server" 2>/dev/null
    server=
}
trap clean_up EXIT

start() { # a fresh record for each run
    clean_up
    rm -rf "$work/received"
    mkdir -p "$work/received"
    python3 -u tests/mail/fake_smtp.py "$work/received" "$work/cert.pem" "$work/key.pem" >"$work/ports" 2>"$work/server.err" &
    server=$!
    local ports=
    for _ in $(seq 1 500); do
        ports=$(sed -n 's/^ports //p' "$work/ports")
        [ -n "$ports" ] && break
        sleep 0.01
    done
    [ -n "$ports" ] || { echo "the fake server never started"; cat "$work/server.err"; exit 1; }
    read -r MAIL_PLAIN_PORT MAIL_TLS_PORT MAIL_REFUSING_PORT <<<"$ports"
    export MAIL_PLAIN_PORT MAIL_TLS_PORT MAIL_REFUSING_PORT MAIL_CA=$work/cert.pem MAIL_DIR=$work/received
}

# Each line of bad_addresses.slop that says `// error: ...` gets that error when it's built, and no other line gets one.
build/sloppy check --machine tests/mail/bad_addresses.slop 2>/dev/null | cut -f3,6 >"$work/bad.got"
grep -n '// error: ' tests/mail/bad_addresses.slop | sed -E 's|^([0-9]+):.*// error: (.*)$|\1\t\2|' >"$work/bad.wanted"
each_wanted_error() {
    local line text
    [ "$(wc -l <"$work/bad.got")" -eq "$(wc -l <"$work/bad.wanted")" ] || return 1
    while IFS=$'\t' read -r line text; do
        grep -qF "$line"$'\t'"this isn't a valid \`Address\`: $text" "$work/bad.got" || return 1
    done <"$work/bad.wanted"
}
if each_wanted_error; then
    pass "an address that's written out is checked when the program is built: $(wc -l <"$work/bad.wanted") wrong ones"
else
    fail "an address that's written out is checked when the program is built"
    cat "$work/bad.got"
fi

if timeout -k 5 300 build/sloppy test --sanitize tests/mail/queue.slop >"$work/queue.out" 2>&1; then
    pass "a mail job: $(tail -1 "$work/queue.out")"
else
    fail "a mail job"
    tail -40 "$work/queue.out"
fi

for flavour in sanitize release; do
    start
    if timeout -k 5 300 build/sloppy test "--$flavour" --no-skips tests/mail/mail.slop >"$work/$flavour.out" 2>&1; then
        pass "$flavour: $(tail -1 "$work/$flavour.out")"
    else
        fail "$flavour"
        tail -40 "$work/$flavour.out"
    fi
    if grep -q -E 'AddressSanitizer|LeakSanitizer|runtime error' "$work/$flavour.out"; then fail "$flavour: the sanitizers reported something"; fi
done
clean_up

# What a program links, and what stays out of a program that doesn't reach it.
plain_cache=$work/plain-cache
XDG_CACHE_HOME=$plain_cache build/sloppy build -o "$work/plain" tests/mail/plain.slop || exit 1
if ldd "$work/plain" | grep -q libssl; then fail "a client with no TLS links OpenSSL"; else pass "a client with no TLS doesn't link OpenSSL"; fi
# goes with the C path: only it compiles these into the cache. What a strict build links is looked at below.
if find "$plain_cache" -name 'sl_net_tls*' | grep -q .; then fail "a client with no TLS builds sl_net_tls.c"; else pass "a client with no TLS doesn't build sl_net_tls.c"; fi
carried build/sloppy tests/mail/plain.slop "$work/plain.carries"
if [ -s "$work/plain.carries" ] && ! grep -q sl_net_tls_config "$work/plain.carries"; then pass "a client with no TLS has nothing of certificates"; else fail "a client with no TLS has something of certificates"; fi
finish_tests
