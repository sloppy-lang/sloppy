#!/usr/bin/env bash
# examples/oidc against a real Keycloak in a container, driven with curl and a cookie jar: no browser, on loopback only. What a real issuer would never send comes from
# tests/oidc/fake_issuer.slop. Not part of test.sh, because it needs Docker. KEYCLOAK_URL uses one that's already running with that realm, which is how a mutation run avoids starting one each time.
# Without it, this runs again under tests/script_fixtures/keycloak.slop, which starts one.
set -uo pipefail
guard_seconds=600
. "$(dirname "$0")/tests/guard.sh"
cd "$(dirname "$0")"
ulimit -c 0
if [ -z "${KEYCLOAK_URL:-}" ] && ! docker info >/dev/null 2>&1; then
    skip_all "test_oidc: no Docker"
fi
mkdir -p build
if [ -z "${SLOPPY_UNDER_FIXTURE:-}" ]; then
    sql/deps.sh || exit 1
    odin build src -out:build/sloppy -debug || exit 1
    kit/build.sh >build/kit.log 2>&1 || { cat build/kit.log; exit 1; }
fi
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$PWD/build/xdg}
export SLOPPY_CHECK_LEAKS=1
if [ -z "${KEYCLOAK_URL:-}" ]; then
    run_under_fixture build/sloppy tests/script_fixtures/keycloak.slop "$@"
fi
work=$PWD/build/oidc-$$
mkdir -p "$work"
pids=()
cleanup() {
    for pid in ${pids[@]+"${pids[@]}"}; do kill "$pid" 2>/dev/null; done
    wait 2>/dev/null
    rm -rf "$work"
}
trap cleanup EXIT

build/sloppy build --sanitize -o "$work/app" ../examples/oidc/main.slop || exit 1
build/sloppy build --sanitize -o "$work/issuer" tests/oidc/fake_issuer.slop || exit 1

test_area="oidc"

keycloak=$KEYCLOAK_URL/realms/sloppy

logs=0
start() { # the program, then its settings, as NAME=value. Sets `log` and `pid`, and waits to be told where it is
    local program=$1
    shift
    logs=$((logs + 1))
    log=$work/log.$logs
    env "$@" "$program" 2>"$log" &
    pid=$!
    pids+=("$pid")
    for _ in $(seq 1 200); do
        grep -qE '^(listening on|issuer at) ' "$log" && return 0
        kill -0 "$pid" 2>/dev/null || return 1
        sleep 0.05
    done
    return 1
}
where() { sed -nE 's/^(listening on|issuer at) //p' "$1" | head -1; }
stop() { # what to call it: it has to stop when told, with nothing leaked
    kill "$pid"
    if wait "$pid"; then pass "$1 stops cleanly, with nothing leaked"; else
        fail "$1 stopped with an error"
        tail -20 "$log"
    fi
}
app() { # the issuer, then any more settings. Sets `base` and `app_log`
    local issuer=$1
    shift
    start "$work/app" "ISSUER=$issuer" CLIENT_ID=sloppy-example CLIENT_SECRET=not-a-secret-outside-this-file PORT=0 "$@" || {
        fail "the example didn't start"
        tail -20 "$log"
        exit 1
    }
    base=$(where "$log")
    app_log=$log
}

# One request. Prints the status, and leaves what came back in `$work/head` and `$work/body`.
get() { curl -sS --noproxy '*' --max-time 20 -o "$work/body" -D "$work/head" -w '%{http_code}' "$@"; }
header() { sed -nE "s/^$1: //Ip" "$work/head" | tr -d '\r'; }
cookie_in() { awk -v name="$2" '$6 == name { print $7 }' "$1"; }
query_value() { sed -nE "s/.*[?&]$2=([^&]*).*/\1/p" <<<"$1"; }
hello() { grep -q Hello "$work/body" && echo true || echo false; } # whether that page greets anyone

# Up to Keycloak sending this browser back, which is `callback` in a new jar, with the login cookie as `login`.
jars=0
log_in_at_keycloak() {
    jars=$((jars + 1))
    jar=$work/jar.$jars
    curl -sS --noproxy '*' --max-time 20 -L -c "$jar" -b "$jar" -o "$work/page" "$base/login"
    local action
    action=$(grep -o '<form[^>]*' "$work/page" | head -1 | grep -o 'action="[^"]*"' | sed 's/^action="//; s/"$//; s/&amp;/\&/g')
    if [ -z "$action" ]; then
        fail "Keycloak's login page has no form"
        sed 's/<[^>]*>//g' "$work/page" | tr -s ' \n' | head -c 400
        return 1
    fi
    get -c "$jar" -b "$jar" --data-urlencode username=ada --data-urlencode password=lovelace "$action" >/dev/null
    callback=$(header location)
    login=$(cookie_in "$jar" login)
    case $callback in "$base/callback?"*) ;; *)
        fail "Keycloak didn't send the browser back, it said \`$callback\`"
        return 1
        ;;
    esac
}
refused() { # what to call it, what the log should say, then what to give curl. It's a 400, that says why in the log, with no session.
    local name=$1 why=$2 code
    shift 2
    code=$(get "$@")
    if [ "$code" != 400 ]; then
        fail "$name: expected a 400, got $code"
    elif header set-cookie | grep -q '^session='; then
        fail "$name: it's a 400, with a session"
    elif ! tail -1 "$app_log" | grep -qF "login refused: $why"; then
        fail "$name: the reason in the log isn't \`$why\`: $(tail -1 "$app_log")"
    else
        pass "$name is refused: $why"
    fi
}

# Against the real one.
app "$keycloak"

code=$(get "$base/")
is "/ when logged out" "200 true" "$code $(grep -qF 'href=/login' "$work/body" && echo true || echo false)"
code=$(get "$base/login")
to=$(header location)
is "/login redirects" 302 "$code"
case $to in "$keycloak/protocol/openid-connect/auth?"*) pass "to the authorization endpoint from discovery" ;; *) fail "/login went to \`$to\`" ;; esac
is "/login asks for a code" code "$(query_value "$to" response_type)"
is "/login asks for the ID token" openid%20profile "$(query_value "$to" scope)"
is "/login says it's S256" S256 "$(query_value "$to" code_challenge_method)"
set_cookie=$(header set-cookie)
case $set_cookie in "login="*"; Path=/; Max-Age=600; HttpOnly; SameSite=Lax") pass "the login cookie is HttpOnly and SameSite=Lax, and not Secure over http" ;; *) fail "the login cookie is \`$set_cookie\`" ;; esac
value=${set_cookie#login=}
value=${value%%;*}
IFS=. read -r state nonce verifier back <<<"$value"
is "the cookie has the state that was sent" "$(query_value "$to" state)" "$state"
is "the cookie has the nonce that was sent" "$(query_value "$to" nonce)" "$nonce"
is "the challenge is the verifier's hash, by OpenSSL" "$(printf %s "$verifier" | openssl dgst -binary -sha256 | openssl base64 -A | tr '+/' '-_' | tr -d =)" "$(query_value "$to" code_challenge)"
is "each secret is 32 random bytes" "43 43 43" "${#state} ${#nonce} ${#verifier}"
is "and the cookie says where to go afterwards, which is the front page" "$(printf / | openssl base64 -A | tr '+/' '-_' | tr -d =)" "$back"
code=$(get "$base/login")
is "a new login has a new state" false "$([ "$(query_value "$(header location)" state)" = "$state" ] && echo true || echo false)"

# All the way through.
log_in_at_keycloak || exit 1
first_callback=$callback
first_login=$login
first_jar=$jar
code=$(get -c "$jar" -b "$jar" "$callback")
is "the callback redirects home" "302 /" "$code $(header location)"
session=$(cookie_in "$jar" session)
is "there's a session in the cookie jar" 43 "${#session}"
is "the login cookie is gone" "" "$(cookie_in "$jar" login)"
header set-cookie | grep -q '^session=.*; Path=/; Max-Age=3600; HttpOnly; SameSite=Lax$' && pass "the session cookie is HttpOnly and SameSite=Lax" || fail "the session cookie is \`$(header set-cookie)\`"
code=$(get -b "$jar" "$base/")
is "/ when logged in says who" "200 true" "$code $(grep -qF 'Hello, ada.' "$work/body" && echo true || echo false)"

# Someone else's browser.
code=$(get "$base/")
is "no cookie isn't logged in" "200 false" "$code $(hello)"
code=$(get -b "session=$(printf 'A%.0s' $(seq 1 43))" "$base/")
is "a forged session isn't logged in" "200 false" "$code $(hello)"
code=$(get -b "session=" "$base/")
is "an empty session isn't logged in" "200 false" "$code $(hello)"

# Going back to the same code, with the cookie that went with it.
refused "a reused code" "the token endpoint said 400" -b "login=$first_login" "$first_callback"

log_in_at_keycloak || exit 1
refused "a callback with no cookie" "no login in progress" "$callback"
log_in_at_keycloak || exit 1
refused "a wrong state" "wrong state" -b "$jar" "${callback/state=/state=x}"
log_in_at_keycloak || exit 1
refused "no state" "no state" -b "$jar" "$(sed -E 's/[?&]state=[^&]*//; s/callback&/callback?/' <<<"$callback")"
log_in_at_keycloak || exit 1
refused "no code" "no code" -b "$jar" "$(sed -E 's/&code=[^&]*//' <<<"$callback")"
log_in_at_keycloak || exit 1
refused "another browser's state" "wrong state" -b "login=$(secret=$(printf 'B%.0s' $(seq 1 43)); echo "$secret.$secret.$secret.Lw")" "$callback"
log_in_at_keycloak || exit 1
IFS=. read -r state nonce verifier back <<<"$login"
refused "a nonce that isn't what went in the token" "wrong nonce" -b "login=$state.wrong.$verifier.$back" "$callback"
log_in_at_keycloak || exit 1
IFS=. read -r state nonce verifier back <<<"$login"
refused "a wrong PKCE verifier" "the token endpoint said 400" -b "login=$state.$nonce.wrong.$back" "$callback"

# Logging out.
kept=$session
code=$(get -b "session=$kept" "$base/")
is "the session is still good before logging out" "200 true" "$code $(hello)"
code=$(get -X GET -b "session=$kept" "$base/logout")
is "GET can't log out" 405 "$code"
code=$(get -X POST -b "session=$kept" "$base/logout")
to=$(header location)
is "logging out clears the cookie" "303 session=; Path=/; Max-Age=0; HttpOnly; SameSite=Lax" "$code $(header set-cookie)"
case $to in "$keycloak/protocol/openid-connect/logout?id_token_hint="*"&post_logout_redirect_uri=http%3A%2F%2F"*) pass "and goes to Keycloak, with the ID token and the way back" ;; *) fail "logging out went to \`$to\`" ;; esac
# In the browser that logged in, as Keycloak asks any other whether it means it.
is "which ends the session there and comes back" "302 $base/" "$(get -b "$first_jar" -c "$first_jar" "$to") $(header location)"
code=$(get -b "session=$kept" "$base/")
is "the old cookie is no good afterwards" "200 false" "$code $(hello)"
is "logging in again asks for a password, as Keycloak's session is gone" "200 true" "$(get -b "$first_jar" -c "$first_jar" -L "$base/login") $(grep -q 'name="password"' "$work/body" && echo true || echo false)"
code=$(get -X POST "$base/logout")
is "logging out with no session is fine" "303 $base/" "$code $(header location)"

stop "the example, after all that"

# A session that runs out.
app "$keycloak" SESSION_SECONDS=2
log_in_at_keycloak || exit 1
code=$(get -c "$jar" -b "$jar" "$callback")
session=$(cookie_in "$jar" session)
code=$(get -b "session=$session" "$base/")
is "a new session works" "200 true" "$code $(hello)"
sleep 3
code=$(get -b "session=$session" "$base/")
is "an expired session doesn't, even if the browser keeps sending it" "200 false" "$code $(hello)"
stop "the example with short sessions"

# Keycloak moves to a new key, as it would on a rotation: one with a higher priority signs from then on. The app has only seen the old one, and the new one has to be found by itself.
app "$keycloak"
log_in_at_keycloak || exit 1
code=$(get -c "$jar" -b "$jar" "$callback")
is "a login before the keys rotate" 302 "$code"
admin=$(curl -sS --noproxy '*' --max-time 20 -d grant_type=password -d client_id=admin-cli -d username=admin -d password=admin "$KEYCLOAK_URL/realms/master/protocol/openid-connect/token" | sed -E 's/.*"access_token":"([^"]+)".*/\1/')
realm_id=$(curl -sS --noproxy '*' --max-time 20 -H "Authorization: Bearer $admin" "$KEYCLOAK_URL/admin/realms/sloppy" | grep -oE '"id":"[^"]+"' | head -1 | cut -d'"' -f4)
kids() { curl -sS --noproxy '*' --max-time 20 "$keycloak/protocol/openid-connect/certs" | grep -oE '"kid":"[^"]+"' | sort; }
kids_before=$(kids)
code=$(get -H "Authorization: Bearer $admin" -H 'Content-Type: application/json' -d "{\"name\":\"rotated\",\"providerId\":\"rsa-generated\",\"providerType\":\"org.keycloak.keys.KeyProvider\",\"parentId\":\"$realm_id\",\"config\":{\"priority\":[\"500\"],\"keySize\":[\"2048\"],\"active\":[\"true\"],\"enabled\":[\"true\"],\"algorithm\":[\"RS256\"]}}" "$KEYCLOAK_URL/admin/realms/sloppy/components")
is "Keycloak takes a new key" 201 "$code"
rotated_key=$(header location)
if [ "$(kids)" != "$kids_before" ]; then pass "Keycloak publishes the new key"; else fail "Keycloak's keys are the same after a rotation"; fi
log_in_at_keycloak || exit 1
code=$(get -c "$jar" -b "$jar" "$callback")
is "a login after the keys rotate, with a \`kid\` the app hasn't seen" "302 /" "$code $(header location)"
if grep -q 'login refused' "$app_log"; then fail "a login was refused around a rotation: $(grep 'login refused' "$app_log" | tail -1)"; else pass "no login was refused around a rotation"; fi
code=$(get -H "Authorization: Bearer $admin" -X DELETE "$rotated_key")
is "and that key can go" 204 "$code"
stop "the example, through a rotation"

# What only a false issuer would do.
start "$work/issuer" || { fail "the fake issuer didn't start"; exit 1; }
fake=$(where "$log")
fake_pid=$pid
fake_log=$log
app "$fake"
fake_login() { # sets `value`, the login cookie, and `state` and `nonce` from it
    get "$base/login" >/dev/null
    value=$(header set-cookie)
    value=${value#login=}
    value=${value%%;*}
    IFS=. read -r state nonce _ <<<"$value"
}
through_fake() { # what to call it, what the log should say, and the kind of token
    fake_login
    refused "$1" "$2" -b "login=$value" "$base/callback?state=$state&code=$3.$nonce"
}
fake_login
code=$(get -b "login=$value" "$base/callback?state=$state&code=ok.$nonce")
is "a good token from the fake works, so what's refused below is refused for the right reason" 302 "$code"
through_fake "an ID token from another issuer" "the ID token: this token is from another issuer" iss
through_fake "an ID token for another client" "the ID token: this token is for another audience" aud
through_fake "an ID token for several clients, with no \`azp\`" "the ID token: this token has no \`azp\`" aud-list
through_fake "an expired ID token" "the ID token: this token has expired" exp
through_fake "an ID token with no \`exp\`" "the ID token: this token has no \`exp\`" no-exp
through_fake "an ID token with another nonce" "wrong nonce" nonce
through_fake "an ID token with no nonce" "wrong nonce" no-nonce
through_fake "an ID token that isn't a JWT" "the ID token: this isn't a JWT that can be read: it doesn't have three parts" not-jwt
through_fake "an ID token that isn't base64url" "the ID token: this isn't a JWT that can be read: its header isn't base64url" not-base64
through_fake "a token response that isn't JSON" "the token response" not-json
through_fake "a token endpoint that says no" "the token endpoint said 400" refused
# Each attack on the signature, with the rest of the token as good as the one above that works.
through_fake "an ID token signed with the wrong key" "the ID token: this token's signature doesn't check out" wrong-key
through_fake "an ID token whose payload was changed after signing" "the ID token: this token's signature doesn't check out" tampered
through_fake "an ID token with \`alg: none\`" "the ID token: this token's header is refused: its \`alg\` isn't one this can check" none
through_fake "an ID token signed with HS256, with the public key as its secret" "the ID token: this token's header is refused: its \`alg\` isn't one this can check" hs256
through_fake "an ID token with a \`crit\`" "the ID token: this token's header is refused: it has a \`crit\`" crit
asked_before=$(curl -sS --noproxy '*' --max-time 5 "$fake/keys-asked")
through_fake "an ID token with an unknown \`kid\`" "the ID token: no key for this token" unknown-kid
through_fake "another with an unknown \`kid\`" "the ID token: no key for this token" unknown-kid
through_fake "and another" "the ID token: no key for this token" unknown-kid
is "three unknown \`kid\`s ask for the keys once" 1 "$(($(curl -sS --noproxy '*' --max-time 5 "$fake/keys-asked") - asked_before))"
fake_login
code=$(get -b "login=$value" "$base/callback?state=$state&code=azp.$nonce")
is "an ID token for several clients, with this one as \`azp\`, works" 302 "$code"
if grep -qE 'eyJ[A-Za-z0-9_-]{8,}' "$app_log"; then fail "the log has a token in it"; else pass "the log has no token in it"; fi
fake_login
code=$(get -c "$work/jar.html" -b "login=$value" "$base/callback?state=$state&code=html.$nonce")
code=$(get -b "$work/jar.html" "$base/")
is "a name with HTML in it is escaped" "200 true" "$code $(grep -qF 'Hello, &lt;b&gt;ada&lt;/b&gt;.' "$work/body" && echo true || echo false)"
stop "the example with a fake issuer"

# Cookies say `Secure` where there's TLS.
app "$fake" BASE_URL=https://app.example.test
code=$(get "$base/login")
header set-cookie | grep -q '; SameSite=Lax; Secure$' && pass "the login cookie is Secure on an https:// site" || fail "the login cookie is \`$(header set-cookie)\` on an https:// site"
query_value "$(header location)" redirect_uri | grep -q '^https%3A%2F%2Fapp.example.test%2Fcallback$' && pass "the redirect URI is where the site says it is" || fail "the redirect URI is \`$(query_value "$(header location)" redirect_uri)\`"
stop "the example on an https:// site"

# It won't start on what the ID token's check can't rely on, and it asks nothing of an address it won't trust. That's why this can name one.
wont_start() { # what to call it, what it should say, then the issuer and any more settings. Exits with 1, having said why
    local name=$1 why=$2 issuer=$3 output code
    shift 3
    output=$(env "ISSUER=$issuer" CLIENT_ID=c CLIENT_SECRET=s PORT=0 "$@" timeout -k 5 20 "$work/app" 2>&1)
    code=$?
    if [ "$code" -eq 1 ] && grep -qF "$why" <<<"$output"; then pass "$name stops it starting"; else fail "$name: exit $code, $output"; fi
}
wont_start "an issuer with no TLS" "the issuer has to be" http://elsewhere.invalid/realms/x
wont_start "an issuer that only looks like loopback" "the issuer has to be" http://127.0.0.1.elsewhere.invalid/realms/x
start "$work/issuer" FAKE_ISSUER=http://127.0.0.1:1/other || { fail "the second fake didn't start"; exit 1; }
wont_start "a discovery document with another issuer" "discovery document" "$(where "$log")"
stop "the fake that says it's someone else"
start "$work/issuer" FAKE_TOKEN_ENDPOINT=http://elsewhere.invalid/token || { fail "the third fake didn't start"; exit 1; }
wont_start "a token endpoint with no TLS" "discovery document" "$(where "$log")"
stop "the fake with its tokens elsewhere"
start "$work/issuer" FAKE_JWKS=http://elsewhere.invalid/keys || { fail "the fourth fake didn't start"; exit 1; }
wont_start "keys from somewhere with no TLS" "has to be \`https://\`" "$(where "$log")"
stop "the fake with its keys elsewhere"
start "$work/issuer" FAKE_JWKS=http://127.0.0.1:1/keys || { fail "the fifth fake didn't start"; exit 1; }
wont_start "keys from somewhere that isn't there" "the issuer's keys" "$(where "$log")"
stop "the fake with no keys"
pid=$fake_pid
log=$fake_log
stop "the fake issuer"

# Over TLS, which is what says whose keys these are.
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$work/key.pem" -out "$work/cert.pem" -days 1 -subj /CN=issuer -addext subjectAltName=IP:127.0.0.1 2>/dev/null || exit 1
start "$work/issuer" "FAKE_CERT=$work/cert.pem" "FAKE_KEY=$work/key.pem" || { fail "the fake with TLS didn't start"; exit 1; }
tls_fake=$(where "$log")
tls_fake_pid=$pid
tls_fake_log=$log
wont_start "an issuer whose certificate doesn't check out" "asking the issuer what it has" "$tls_fake"
app "$tls_fake" "SSL_CERT_FILE=$work/cert.pem"
fake_login
code=$(get -b "login=$value" "$base/callback?state=$state&code=ok.$nonce")
is "a login with the issuer's certificate checked" 302 "$code"
stop "the example over TLS"
pid=$tls_fake_pid
log=$tls_fake_log
stop "the fake with TLS"

# And that it fitted.
if [ -n "${KEYCLOAK_CONTAINER:-}" ]; then
    is "Keycloak wasn't killed for memory" false "$(docker inspect --format '{{.State.OOMKilled}}' "$KEYCLOAK_CONTAINER")"
    is "Keycloak's limits are what they should be" "1073741824 1073741824 2000000000" "$(docker inspect --format '{{.HostConfig.Memory}} {{.HostConfig.MemorySwap}} {{.HostConfig.NanoCpus}}' "$KEYCLOAK_CONTAINER")"
    pass "Keycloak ended at $(docker stats --no-stream --format '{{.MemUsage}}' "$KEYCLOAK_CONTAINER")"
fi

if [ "$failures" -gt 0 ]; then
    echo "FAILED oidc: $failures"
    exit 1
fi
echo "ok oidc"
