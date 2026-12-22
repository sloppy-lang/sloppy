#!/usr/bin/env bash
# `import std/oidc`, with no container and no network beyond loopback: tests/oidc_library/oidc.slop has a provider in the same program that does as it's told, and
# every refusal there is. Under ASan and UBSan with leak checks, and again in `--release`, as ASan bypasses the free lists. Then what a program pays for it.
# A real Keycloak is ../test_oidc.sh and ../test_spa.sh, which need Docker. OIDC_FUZZ says how many hostile callbacks to try, each time, and
# SLOPPY_OIDC_FLAVOURS which builds, as a mutation run needs only one.
set -u
guard_seconds=900
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
if ! pkg-config --exists libcrypto; then
    skip_all "tests/oidc_library: pkg-config can't find libcrypto"
fi
work=$PWD/build/oidc_library
rm -rf "$work"
mkdir -p "$work"
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$PWD/build/xdg}
export SLOPPY_CHECK_LEAKS=1

test_area="oidc"

for flavour in ${SLOPPY_OIDC_FLAVOURS:-sanitize release}; do
    OIDC_DB=$work/$flavour.db timeout -k 5 400 build/sloppy test --timeout 300 "--$flavour" tests/oidc_library/oidc.slop >"$work/out" 2>&1
    code=$?
    if [ "$code" -eq 0 ] && grep -q ', 0 failed' "$work/out" && ! grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked ' "$work/out"; then
        pass "--$flavour: $(tail -1 "$work/out")"
    else
        fail "--$flavour: exit code $code"
        grep -v '^ok ' "$work/out" | cut -c1-600 | sed 's/^/  | /' | tail -40
    fi
    # What's said on the way, as a program's log would have it, has no token in it and no secret.
    if grep -qE 'eyJ[A-Za-z0-9_-]{8,}|not-a-secret-outside-this-file|refresh-[0-9]' "$work/out"; then
        # A failed assert shows what it compared, tokens and all, so this only counts in a run that passed.
        [ "$code" -eq 0 ] && fail "--$flavour: what was said has a token or a secret in it: $(grep -oE 'eyJ[A-Za-z0-9_-]{8,}|not-a-secret-outside-this-file|refresh-[0-9]' "$work/out" | head -1 | cut -c1-20)"
    else
        pass "--$flavour: what was said has no token and no secret in it"
    fi
done

# What a program pays: nothing without the import, and no sessions and no database for the login alone.
carried build/sloppy tests/image/plain.slop "$work/plain.carries"
check "a program that doesn't import it has none of it" [ -s "$work/plain.carries" ] && check "not even a name" sh -c "! grep -qi 'oidc' '$work/plain.carries'"
cat >"$work/alone.slop" <<'EOF'
import std/fetch
import std/http
import std/oidc
import std/env

type Claims = { preferredUsername: string }

fn main(): Result<void> {
  let provider = try oidc.discover(fetch.client(), env.get("ISSUER") ?? "").context("discovery")
  let client = oidc.client(provider, "shop", "http://127.0.0.1:8000/callback")
  return http.app()
    .get("/login", _ => client.login())
    .get("/callback", req => match client.finish<Claims>(req) {
      Ok(login) => client.cleared(http.redirect(login.returnTo))
      Err(_) => client.cleared(http.status(.BadRequest, "That login didn't work.\n"))
    })
    .listen("127.0.0.1", 8000)
}
EOF
carried build/sloppy "$work/alone.slop" "$work/alone.carries" || fail "a program with the login alone doesn't build: $(head -5 "$work/alone.carries.err")"
check "the login alone brings no sessions and no database with it" sh -c "! grep -q 'sl_sqlite_\|sl_pg_\|session_row\|Sessions' '$work/alone.carries'"

# With sessions, what's refused is said on standard error, and in a program with `log`, to its logger.
with_sessions() { # the imports before it
    printf '%s\n' "$@" 'import std/env' 'import std/fetch' 'import std/http' 'import std/oidc' 'import std/session' '' 'type Claims = { preferredUsername: string }' '' 'fn main(): Result<void> {' \
        '  let provider = try oidc.discover(fetch.client(), env.get("ISSUER") ?? "").context("discovery")' \
        '  let logins = oidc.logins<Claims, string>(oidc.client(provider, "shop", "http://127.0.0.1:8000/callback"), session.memory(), login => Ok(login.claims.preferredUsername))' \
        '  return logins.appRoutes(http.app().get("/", req => "Hello, ${logins.user(req) ?? "nobody"}.")).listen("127.0.0.1", 8000)' '}'
}
with_sessions >"$work/plainly.slop"
with_sessions 'import std/log' >"$work/logged.slop"
carried build/sloppy "$work/plainly.slop" "$work/plainly.carries" || fail "a program with logins doesn't build: $(head -5 "$work/plainly.carries.err")"
carried build/sloppy "$work/logged.slop" "$work/logged.carries" || fail "a program with logins and \`log\` doesn't build: $(head -5 "$work/logged.carries.err")"
check "without \`log\`, none of it is there" sh -c "grep -q 'login refused' '$work/plainly.carries' && ! grep -q 'sl_log_' '$work/plainly.carries'"
check "with it, a refusal goes to the logger \`oidc\`" sh -c "grep -q 'login refused' '$work/logged.carries' && grep -q 'sl_log_' '$work/logged.carries' && grep -qx 'text oidc' '$work/logged.carries'"

if [ "$failures" -gt 0 ]; then
    echo "FAILED tests/oidc_library: $failures"
    exit 1
fi
echo "ok tests/oidc_library"
