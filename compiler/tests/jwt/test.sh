#!/usr/bin/env bash
# `import std/jwt`, needing no network beyond loopback and no container. rfc.slop is what's published, verify.slop is every refusal and the fuzzing, and remote.slop is a JWKS endpoint
# that does as it's told. All of it under ASan and UBSan with leak checks, and again in `--release`, as ASan bypasses the free lists, with the language's own leak check. The keys are fixed,
# and in keys/: only what's signed with them is made here. SLOPPY_JWT_FUZZ says how many tokens to fuzz with, each time.
set -u
guard_seconds=900
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
if ! pkg-config --exists libcrypto; then
    skip_all "tests/jwt: pkg-config can't find libcrypto"
fi
work=$PWD/build/jwt
rm -rf "$work"
mkdir -p "$work"
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$PWD/build/xdg}
export SLOPPY_CHECK_LEAKS=1

test_area="jwt"
judged() { # what to call it, then the command: its exit code says, and its output is shown if that's bad
    local name=$1 output=$work/output
    shift
    if timeout -k 5 300 "$@" >"$output" 2>&1; then
        pass "$name: $(tail -1 "$output")"
    else
        fail "$name"
        # What failed comes first, as a leak report after it can be longer than the tail.
        grep -m 5 'FAILED' "$output"
        tail -30 "$output"
    fi
}

# A mutation run needs only the one, and it's a lot of runs.
for flavour in ${SLOPPY_JWT_FLAVOURS:-sanitize release}; do
    for program in rfc verify remote; do
        build/sloppy build "--$flavour" -o "$work/$program-$flavour" "tests/jwt/$program.slop" || exit 1
    done
    timeout -k 5 60 "$work/rfc-$flavour" >"$work/rfc.out" 2>&1
    code=$?
    sed -n 's|.*// expect: ||p' tests/jwt/rfc.slop >"$work/rfc.wanted"
    if [ "$code" -eq 0 ] && cmp -s "$work/rfc.out" "$work/rfc.wanted"; then
        pass "$flavour: the published tokens and keys come out as they should: $(wc -l <"$work/rfc.wanted") of them"
    else
        fail "$flavour: the published tokens and keys, with exit $code:"
        diff "$work/rfc.wanted" "$work/rfc.out" | head -20
    fi
    judged "$flavour: each refusal" "$work/verify-$flavour"
    judged "$flavour: fuzzing" "$work/verify-$flavour" fuzz "${SLOPPY_JWT_FUZZ:-100000}"
    judged "$flavour: a JWKS endpoint" "$work/remote-$flavour"
done

# What a program pays. It's by what it reaches, whatever it imports.
linked() { ldd "$1" | grep -qE "lib$2\."; }
pays_nothing() { # a name, and a program that shouldn't have any of this
    local name=$1 source=$2 cache=$work/cache-$1
    XDG_CACHE_HOME=$cache build/sloppy build --release -o "$work/$name" "$source" || exit 1
    if linked "$work/$name" crypto; then fail "$name links libcrypto"; else pass "$name doesn't link libcrypto"; fi
    # goes with the C path: only it compiles these into the cache. What a strict build links is looked at below.
    if find "$cache" -name 'sl_crypto_openssl.o' | grep -q .; then fail "$name builds sl_crypto_openssl.c"; else pass "$name doesn't build sl_crypto_openssl.c"; fi
    carried build/sloppy "$source" "$work/$name.carries"
    if [ -s "$work/$name.carries" ] && ! grep -q sl_openssl_ "$work/$name.carries"; then pass "$name has nothing that calls it"; else fail "$name has something that calls it"; fi
}
pays_nothing "sha256" tests/jwt/only_sha256.slop
pays_nothing "unused" tests/jwt/only_imported.slop
"$work/sha256" >"$work/sha256.out"
if [ "$(cat "$work/sha256.out")" = "ungWv48Bz-pBQUDeXa4iI7ADYaOWF3qctBD_YfIAFa0" ]; then pass "and sha256 works there"; else fail "sha256 said $(cat "$work/sha256.out")"; fi

# A set of keys that's fixed has nothing to ask, and it isn't given any of what asking needs.
build/sloppy build --release -o "$work/fixed" tests/image/jwt.slop || exit 1
if linked "$work/fixed" crypto; then pass "a program that verifies links libcrypto"; else fail "a program that verifies doesn't link libcrypto"; fi
if linked "$work/fixed" ssl; then fail "a program that verifies links libssl"; else pass "a program that verifies doesn't link libssl"; fi
carried build/sloppy tests/image/jwt.slop "$work/fixed.carries"
if [ -s "$work/fixed.carries" ] && ! grep -q 'sl_fetch_' "$work/fixed.carries"; then pass "fixed keys don't pull in \`fetch\`"; else fail "fixed keys pull in \`fetch\`"; fi
if "$work/fixed" "$(cat tests/jwt/keys/issuer.jwks)" "$(cat tests/jwt/keys/sample.token)" >"$work/fixed.out" 2>&1 && [ "$(cat "$work/fixed.out")" = ada ]; then pass "and they work there"; else fail "fixed keys said $(cat "$work/fixed.out")"; fi

if [ "$failures" -gt 0 ]; then
    echo "FAILED jwt: $failures"
    exit 1
fi
echo "ok jwt"
