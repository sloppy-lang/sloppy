#!/usr/bin/env bash
# `import std/mail` against Mailpit, a real mail server, in a container with 256 MB and one CPU that's gone when this ends. It wants STARTTLS, with a certificate made
# here, and a login. What arrived is read back through its HTTP API: text, HTML, names, attachments, an inline image and subjects that aren't ASCII. Not part of
# test.sh, because it needs Docker; tests/mail/test.sh is the fake server's, which is.
set -uo pipefail
guard_seconds=600
. "$(dirname "$0")/tests/guard.sh"
cd "$(dirname "$0")"
ulimit -c 0
if ! docker info >/dev/null 2>&1; then
    skip_all "test_mail: no Docker"
fi
mkdir -p build
sql/deps.sh || exit 1
odin build src -out:build/sloppy -debug || exit 1
kit/build.sh >build/kit.log 2>&1 || { cat build/kit.log; exit 1; }
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$PWD/build/xdg}
export SLOPPY_CHECK_LEAKS=1
test_area="mail"
work=$PWD/build/mailpit-$$
mkdir -p "$work"
trap 'rm -rf "$work"' EXIT

# Mailpit reads the key as a user of its own, so it can't be private to this one. It's made here, lasts two days, and goes with the directory.
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout "$work/key.pem" -out "$work/cert.pem" -days 2 -subj /CN=localhost \
    -addext "subjectAltName=DNS:localhost" 2>/dev/null || exit 1
chmod 755 "$work"
chmod 644 "$work/key.pem" "$work/cert.pem"

if MAILPIT_CERTS=$work timeout -k 10 400 build/sloppy test --no-skips tests/mail/mailpit.slop >"$work/out" 2>&1; then
    pass "Mailpit: $(tail -1 "$work/out")"
else
    fail "Mailpit"
    tail -60 "$work/out"
fi
finish_tests
