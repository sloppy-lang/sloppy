#!/usr/bin/env bash
# examples/spa against a real Keycloak and PostgreSQL in containers, driven with curl and a cookie jar in place of a browser. Not part of test.sh, because it needs
# Docker. KEYCLOAK_URL and DATABASE_URL use ones that are already running, with examples/spa/realm.json imported; without them, this runs again under
# tests/script_fixtures/spa.slop, which starts both. If examples/spa/web/node_modules is there, the page is built from the server's document and served;
# otherwise a stand-in page with the same marker is. Either way it's taken into the server, which is built from a copy of the example, so its own `web/dist`
# is left alone. Keycloak posts back-channel logouts from its container, so the server listens on Docker's bridge.
set -uo pipefail
guard_seconds=900
. "$(dirname "$0")/tests/guard.sh"
cd "$(dirname "$0")"
ulimit -c 0
if [ -z "${KEYCLOAK_URL:-}" ] && ! docker info >/dev/null 2>&1; then
    skip_all "test_spa: no Docker"
fi
mkdir -p build
if [ -z "${SLOPPY_UNDER_FIXTURE:-}" ]; then
    sql/deps.sh || exit 1
    odin build src -out:build/sloppy -debug || exit 1
    kit/build.sh >build/kit.log 2>&1 || { cat build/kit.log; exit 1; }
fi
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$PWD/build/xdg}
export SLOPPY_CHECK_LEAKS=1
if [ -z "${KEYCLOAK_URL:-}" ] || [ -z "${DATABASE_URL:-}" ]; then
    run_under_fixture build/sloppy tests/script_fixtures/spa.slop "$@"
fi
example=$(cd ../examples/spa && pwd)
work=$PWD/build/spa-$$
mkdir -p "$work"
pid=
cleanup() {
    [ -n "$pid" ] && kill "$pid" 2>/dev/null
    wait 2>/dev/null
    rm -rf "$work"
}
trap cleanup EXIT
test_area="spa"

copy=$work/example
mkdir -p "$copy/web"
cp -r "$example/sloppy.scoop" "$example/src" "$example/config" "$copy/" || exit 1
build/sloppy build --sanitize -o "$work/server" "$copy" || exit 1
build/sloppy build --sanitize -o "$work/service" "$example/service.slop" || exit 1

# The page, built from the server's own document when its packages are here. Nothing here fetches them. The document is written where there are no
# settings, as it needs none.
(cd "$work" && "$work/server" openapi "$work/openapi.json") || fail "it didn't write its document without its settings"
check "the document has the cards" grep -qF '"/api/cards/{id}"' "$work/openapi.json"
tools=$example/web/node_modules/.bin
if command -v node >/dev/null && [ -x "$tools/tsc" ] && [ -x "$tools/vite" ] && [ -x "$tools/openapi-typescript" ]; then
    (cd "$example/web" && "$tools/openapi-typescript" "$work/openapi.json" -o src/api.d.ts >/dev/null 2>&1) && pass "the page's types from the document" || fail "the page's types from the document"
    (cd "$example/web" && "$tools/tsc" --noEmit) && pass "the page typechecks against them" || fail "the page doesn't typecheck against them"
    (cd "$example/web" && "$tools/vite" build --logLevel warn --outDir "$copy/web/dist" --emptyOutDir) && pass "the page builds" || fail "the page doesn't build"
else
    skip "spa: the page's types, typecheck and build, because web/node_modules isn't here. \`bun install --frozen-lockfile\` in web/ fetches them"
    mkdir -p "$copy/web/dist/assets"
    printf '<!doctype html><title>Board</title><!--first-page--><script type="module" src="/assets/page.js"></script>\n' >"$copy/web/dist/index.html"
    echo 'console.log("page")' >"$copy/web/dist/assets/page.js"
    cp "$example/web/public/favicon.svg" "$copy/web/dist/" || exit 1 # as Vite copies `public`
fi
# Again, now that there's a page to take in.
build/sloppy build --sanitize -o "$work/server" "$copy" || exit 1

# Where Keycloak's container can reach this machine, and a port there.
host=$(docker network inspect bridge --format '{{(index .IPAM.Config 0).Gateway}}' 2>/dev/null)
host=${host:-172.17.0.1}
port=$(python3 -I -c "import socket; s = socket.socket(); s.bind(('$host', 0)); print(s.getsockname()[1])") || { fail "no port on $host"; exit 1; }
base=http://$host:$port
realm=$KEYCLOAK_URL/realms/spa

# Keycloak sends people back to, and posts its logouts to, wherever this run is.
admin_token() { curl -sS --noproxy '*' --max-time 20 -d grant_type=password -d client_id=admin-cli -d username=admin -d password=admin "$KEYCLOAK_URL/realms/master/protocol/openid-connect/token" | python3 -I -c 'import json, sys; print(json.load(sys.stdin)["access_token"])'; }
admin=$(admin_token)
client_id=$(curl -sS --noproxy '*' --max-time 20 -H "Authorization: Bearer $admin" "$KEYCLOAK_URL/admin/realms/spa/clients?clientId=spa" | python3 -I -c 'import json, sys; print(json.load(sys.stdin)[0]["id"])')
point_keycloak_at() { # where back-channel logouts go
    curl -sS --noproxy '*' --max-time 20 -H "Authorization: Bearer $admin" "$KEYCLOAK_URL/admin/realms/spa/clients/$client_id" | python3 -I -c '
import json, sys
client = json.load(sys.stdin)
client["redirectUris"] = ["http://127.0.0.1:*", sys.argv[1] + "/*"]
client["attributes"]["post.logout.redirect.uris"] = "http://127.0.0.1:*##" + sys.argv[1] + "/*"
client["attributes"]["backchannel.logout.url"] = sys.argv[2]
print(json.dumps(client))' "$base" "$1" >"$work/client.json"
    curl -sS --noproxy '*' --max-time 20 -o /dev/null -w '%{http_code}' -X PUT -H "Authorization: Bearer $admin" -H 'Content-Type: application/json' --data-binary @"$work/client.json" "$KEYCLOAK_URL/admin/realms/spa/clients/$client_id"
}
is "Keycloak takes this run's addresses" 204 "$(point_keycloak_at "$base/auth/backchannel-logout")"

logs=0
start() { # any more settings, as NAME=value. Sets `log` and `pid`
    logs=$((logs + 1))
    log=$work/log.$logs
    (cd "$example" && exec env SPA_ISSUER="$realm" SPA_DATABASE="$DATABASE_URL" SPA_HOST="$host" SPA_PORT="$port" SPA_BASE="$base" SPA_OPENAPI_FILE="$work/written.json" "$@" "$work/server") 2>"$log" &
    pid=$!
    for _ in $(seq 1 200); do
        grep -q '^listening on ' "$log" && return 0
        kill -0 "$pid" 2>/dev/null || break
        sleep 0.05
    done
    fail "the server didn't start"
    tail -20 "$log"
    exit 1
}
stop() { # what to call it: it has to stop when told, with nothing leaked
    kill "$pid"
    if wait "$pid"; then pass "$1 stops cleanly, with nothing leaked"; else
        fail "$1 stopped with an error"
        tail -20 "$log"
    fi
    pid=
}

# One request. Prints the status, and leaves what came back in `$work/head` and `$work/body`.
get() { curl -sS --noproxy '*' --max-time 20 -o "$work/body" -D "$work/head" -w '%{http_code}' "$@"; }
header() { sed -nE "s/^$1: //Ip" "$work/head" | tr -d '\r'; }
json() { python3 -I -c "import json, sys; v = json.load(open(sys.argv[1])); print($1)" "$work/body"; } # an expression of `v`, the body
send() { get -H 'Content-Type: application/json' "$@"; } # what the page's own requests are like: from its own origin, as a browser says
from_page() { send -H 'Sec-Fetch-Site: same-origin' -H "Origin: $base" "$@"; }
# The page's first data, as the page reads it: the text of its `<script type="application/json">`, as JSON.
first_page() { python3 -I -c '
import json, re, sys
page = open(sys.argv[1]).read()
found = re.findall(r"<script type=\"application/json\" id=\"first-page\">(.*?)</script>", page, re.S)
print(json.dumps(json.loads(found[0]), sort_keys=True) if len(found) == 1 else "none")' "$work/body"; }

# Up to Keycloak sending this browser back, then the callback. Leaves the cookies in `$jar`.
jars=0
log_in() { # who, and their password
    jars=$((jars + 1))
    jar=$work/jar.$jars
    curl -sS --noproxy '*' --max-time 20 -L -c "$jar" -b "$jar" -o "$work/page" "$base/auth/login"
    local action callback
    action=$(grep -o '<form[^>]*' "$work/page" | head -1 | grep -o 'action="[^"]*"' | sed 's/^action="//; s/"$//; s/&amp;/\&/g')
    [ -n "$action" ] || { fail "Keycloak's login page has no form"; return 1; }
    get -c "$jar" -b "$jar" --data-urlencode "username=$1" --data-urlencode "password=$2" "$action" >/dev/null
    callback=$(header location)
    case $callback in "$base/auth/callback?"*) ;; *)
        fail "Keycloak didn't send the browser back, it said \`$callback\`"
        return 1
        ;;
    esac
    code=$(get -c "$jar" -b "$jar" "$callback")
}

start

# Health, and the page before anyone's logged in.
is "it's up" 200 "$(get "$base/livez")"
is "it's ready, as its database answers" '200 ok ok' "$(get "$base/readyz") $(json 'v["status"], v["checks"]["db"]["status"]' | tr -d "(),'")"
is "the page" "200 text/html; charset=utf-8" "$(get "$base/") $(header content-type)"
is "with its first data in it: nobody, and no cards" '{"cards": [], "user": null}' "$(first_page)"
is "a path of the page's own gets the page too" '200 {"cards": [], "user": null}' "$(get "$base/cards/somewhere") $(first_page)"
script=$base/$(grep -o 'assets/[^"]*\.js' "$work/body" | head -1)
is "and what it loads, from the program itself, to be kept a year" "200 public, max-age=31536000, immutable" "$(get "$script") $(header cache-control)"
is "which a browser that has it doesn't get again" 304 "$(get -H "If-None-Match: $(header etag)" "$script")"
is "an asset that isn't there is a 404, not the page" "404 application/problem+json" "$(get "$base/assets/nothing.js") $(header content-type)"
is "the icon from web/public, at the root, which a browser asks about each time" "200 image/svg+xml no-cache" "$(get "$base/favicon.svg") $(header content-type) $(header cache-control)"
is "and it's that file" "$(cat "$example/web/public/favicon.svg")" "$(cat "$work/body")"
is "a wrong URL under the API doesn't get the page" "404 application/problem+json" "$(get "$base/api/nothing") $(header content-type)"
is "the API needs a session" '401 application/problem+json unauthorized' "$(get "$base/api/cards") $(header content-type) $(json 'v["code"]')"
is "a made-up session isn't one" 401 "$(get -b "session=$(printf 'A%.0s' $(seq 1 43))" "$base/api/me")"
is "its own document" "$(cat "$work/openapi.json")" "$(curl -sS --noproxy '*' --max-time 10 "$base/api/openapi.json")"
is "which it wrote as it started, for the page's types to follow it" "$(cat "$work/openapi.json")" "$(cat "$work/written.json")"

# Logging in.
code=$(get "$base/auth/login")
is "/auth/login goes to Keycloak" 302 "$code"
case $(header location) in "$realm/protocol/openid-connect/auth?"*code_challenge_method=S256*) pass "with PKCE" ;; *) fail "/auth/login went to \`$(header location)\`" ;; esac
log_in ada lovelace || exit 1
is "the callback goes to the page" "302 /" "$code $(header location)"
session=$(awk '$6 == "session" { print $7 }' "$jar")
is "the browser holds a session id and nothing else" 43 "${#session}"
header set-cookie | grep -q '^session=[A-Za-z0-9_-]*; Path=/; HttpOnly; SameSite=Lax$' && pass "it's HttpOnly and SameSite=Lax, for this browser session, and not Secure over http" || fail "the session cookie is \`$(header set-cookie)\`"
ada=$jar
is "who's logged in" '200 ada True' "$(get -b "$ada" "$base/api/me") $(json 'v["name"], "board-admin" in v["roles"]' | tr -d "(),'")"

# Cards, with something hostile in one.
hostile="</script><script>alert(1)</script> <!-- & $(printf '\342\200\250')" # that last is U+2028, a line separator to older JavaScript
is "a card" '201 ada False' "$(from_page -b "$ada" -d "{\"title\":\"$hostile\"}" "$base/api/cards") $(json 'v["owner"], v["done"]' | tr -d "(),'")"
card=$(json 'v["id"]')
is "with a v7 id" 7 "${card:14:1}"
is "an empty title says why" '400 a card needs a title, of 200 bytes at most' "$(from_page -b "$ada" -d '{"title":"  "}' "$base/api/cards") $(json 'v["problems"][0]["message"]')"
is "another" 201 "$(from_page -b "$ada" -d '{"title":"second"}' "$base/api/cards")"
second=$(json 'v["id"]')
is "ticked off" '200 True' "$(from_page -b "$ada" -X PATCH -d '{"done":true}' "$base/api/cards/$second") $(json 'v["done"]')"
is "renamed, keeping what it doesn't say" '200 renamed True' "$(from_page -b "$ada" -X PATCH -d '{"title":"renamed"}' "$base/api/cards/$second") $(json 'v["title"], v["done"]' | tr -d "(),'")"
is "one that isn't there" '404 no_such_card' "$(from_page -b "$ada" -X PATCH -d '{"done":true}' "$base/api/cards/0193a7b2-c4d5-7e6f-8a1b-2c3d4e5f6071") $(json 'v["code"]')"

# The page with them in it: what a script there reads is what the API says, and nothing in a title ends the script early.
get -b "$ada" "$base/" >/dev/null
from_api=$(curl -sS --noproxy '*' --max-time 10 -b "$ada" "$base/api/first-page" | python3 -I -c 'import json, sys; print(json.dumps(json.load(sys.stdin), sort_keys=True))')
is "the page's first data is what the API answers" "$from_api" "$(first_page)"
is "with both cards and who's asking" "ada 2" "$(python3 -I -c 'import json, sys; v = json.loads(sys.argv[1]); print(v["user"]["name"], len(v["cards"]))' "$from_api")"
is "a title's \`</script>\` can't end the script: there's this one's end and the page's own script's" 2 "$(grep -o '</script>' "$work/body" | wc -l | tr -d ' ')"
only_json() { python3 -I -c '
import re, sys
found = re.search(r"id=\"first-page\">(.*?)</script>", open(sys.argv[1]).read(), re.S)
sys.exit(0 if found and not any(c in found.group(1) for c in "<>&") and "alert(1)" in found.group(1) else 1)' "$work/body"; }
check "as there's no markup in it at all, though a title has some" only_json
is "and the page isn't kept" no-store "$(header cache-control)"

# Requests from a page on another site are refused, whatever the cookie.
is "a write from another site's page" '403 forbidden' "$(send -b "$ada" -H 'Origin: https://elsewhere.example' -d '{"title":"x"}' "$base/api/cards") $(json 'v["code"]')"
is "or one its browser says is from another site" 403 "$(send -b "$ada" -H 'Sec-Fetch-Site: cross-site' -X PATCH -d '{"done":false}' "$base/api/cards/$second")"
is "a logout from another site's form" 403 "$(get -b "$ada" -H 'Sec-Fetch-Site: cross-site' -X POST "$base/auth/logout")"
is "and nothing changed" '200 True' "$(get -b "$ada" "$base/api/cards") $(json 'v[1]["done"]')"

# Someone else: they see the board, change only their own cards, and remove nothing.
log_in grace hopper || exit 1
grace=$jar
is "grace sees the board" '200 2' "$(get -b "$grace" "$base/api/cards") $(json 'len(v)')"
is "but can't change ada's card, and is told whose it is" '403 not_yours ada' "$(from_page -b "$grace" -X PATCH -d '{"done":false}' "$base/api/cards/$second") $(json 'v["code"], v["owner"]' | tr -d "(),'")"
is "nor remove one, without the role" '403 forbidden board-admin' "$(from_page -b "$grace" -X DELETE "$base/api/cards/$second") $(json 'v["code"], v["needs"]' | tr -d "(),'")"
is "which ada has" 204 "$(from_page -b "$ada" -X DELETE "$base/api/cards/$second")"
is "and it's gone" '200 1' "$(get -b "$ada" "$base/api/cards") $(json 'len(v)')"

# Another service, with a token of its own from the client credentials grant.
is "a service needs a token, and is told it's a bearer token" '401 Bearer unauthorized' "$(get "$base/api/service/cards") $(header www-authenticate) $(json 'v["code"]')"
is "and a session cookie isn't one" 401 "$(get -b "$ada" "$base/api/service/cards")"
token=$(curl -sS --noproxy '*' --max-time 20 -d grant_type=client_credentials -d client_id=spa-service -d client_secret=another-not-a-secret "$realm/protocol/openid-connect/token" | python3 -I -c 'import json, sys; print(json.load(sys.stdin)["access_token"])')
is "with one, it reads the board" '200 1' "$(get -H "Authorization: Bearer $token" "$base/api/service/cards") $(json 'len(v)')"
is "a changed token doesn't, and is told to get another" '401 Bearer error="invalid_token" invalid_token' "$(get -H "Authorization: Bearer ${token%?}x" "$base/api/service/cards") $(header www-authenticate) $(json 'v["code"]')"
if grep -qE 'eyJ[A-Za-z0-9_-]{8,}' "$log"; then fail "the log has a token in it"; else pass "the log has no token in it"; fi
output=$(SPA_ISSUER=$realm SPA_BASE=$base timeout -k 5 30 "$work/service" 2>&1)
check "service.slop does the same with \`fetch\`" grep -qF '[ ] </script><script>alert(1)</script> <!-- & ' <<<"$output"

# Logging in is limited, and only logging in.
codes=$(for _ in $(seq 1 25); do curl -sS --noproxy '*' --max-time 10 -o /dev/null -w '%{http_code}\n' "$base/auth/login"; done | sort | uniq -c | awk '{ print $2 }' | tr '\n' ' ')
is "too many logins at once are refused" "302 429 " "$codes"
is "and the rest of the API isn't" 200 "$(get -b "$ada" "$base/api/me")"

# Sessions are in the database, so they outlive the server, and an access token about to run out is refreshed first.
stop "the server, with sessions"
start SPA_REFRESH_BEFORE=1h
is "ada's session outlived it" 200 "$(get -b "$ada" "$base/api/me")"
check "and its tokens were refreshed, as they were all about to run out" grep -q "refreshed a session's tokens" "$log"
asking=()
for n in 1 2 3 4 5 6; do
    curl -sS --noproxy '*' --max-time 20 -o /dev/null -w '%{http_code}\n' -b "$ada" "$base/api/me" >"$work/at.$n" &
    asking+=($!)
done
wait "${asking[@]}"
is "requests at once that each refresh all work" "200 200 200 200 200 200 " "$(cat "$work"/at.* | tr '\n' ' ')"

# Keycloak ending a session without telling this server: the next refresh is refused, and that ends it here too.
is "Keycloak can't post here for now" 204 "$(point_keycloak_at "http://$host:1/nowhere")"
user_id() { curl -sS --noproxy '*' --max-time 20 -H "Authorization: Bearer $admin" "$KEYCLOAK_URL/admin/realms/spa/users?username=$1&exact=true" | python3 -I -c 'import json, sys; print(json.load(sys.stdin)[0]["id"])'; }
admin=$(admin_token)
is "Keycloak logs grace out" 204 "$(get -X POST -H "Authorization: Bearer $admin" "$KEYCLOAK_URL/admin/realms/spa/users/$(user_id grace)/logout")"
is "so her next refresh is refused, and her session here ends" 401 "$(get -b "$grace" "$base/api/me")"
check "saying why" grep -q "refresh refused, so the session ends" "$log"
is "for good" 401 "$(get -b "$grace" "$base/api/me")"
stop "the server that refreshes everything"

# Back-channel logout: Keycloak posts a signed logout token from its own server, which no browser sends, so the check for other sites lets it through.
start
is "Keycloak posts here again" 204 "$(point_keycloak_at "$base/auth/backchannel-logout")"
log_in ada lovelace || exit 1
ada_again=$jar
is "ada in a second browser" 200 "$(get -b "$ada_again" "$base/api/me")"
admin=$(admin_token)
is "Keycloak logs ada out of everything" 204 "$(get -X POST -H "Authorization: Bearer $admin" "$KEYCLOAK_URL/admin/realms/spa/users/$(user_id ada)/logout")"
ended() { grep -q "back-channel logout ended" "$log"; }
for _ in $(seq 1 100); do ended && break; sleep 0.1; done
check "and tells this server, which ends her sessions" ended
is "both browsers are logged out" "401 401" "$(get -b "$ada" "$base/api/me") $(get -b "$ada_again" "$base/api/me")"
is "a logout token that isn't one is refused" "400 no-store" "$(get --data-urlencode logout_token=not.a.token "$base/auth/backchannel-logout") $(header cache-control)"
is "and so is none" 400 "$(get -X POST "$base/auth/backchannel-logout")"
is "and a real one from another site's page" 403 "$(get -H 'Sec-Fetch-Site: cross-site' --data-urlencode logout_token=x "$base/auth/backchannel-logout")"

# Logging out here ends the session at Keycloak too, which comes back to the page.
log_in grace hopper || exit 1
old=$(awk '$6 == "session" { print $7 }' "$jar")
code=$(get -b "$jar" -c "$jar" -H 'Sec-Fetch-Site: same-origin' -H "Origin: $base" -X POST "$base/auth/logout")
to=$(header location)
is "logging out goes to Keycloak, and clears the cookie" "303 session=; Path=/; Max-Age=0; HttpOnly; SameSite=Lax" "$code $(header set-cookie)"
case $to in "$realm/protocol/openid-connect/logout?id_token_hint="*"&post_logout_redirect_uri=http%3A%2F%2F"*) pass "with the ID token and the way back" ;; *) fail "logging out went to \`$to\`" ;; esac
is "which ends it there and comes back" "302 $base/" "$(get -b "$jar" -c "$jar" "$to") $(header location)"
is "the old cookie is no good" 401 "$(get -b "session=$old" "$base/api/me")"
is "logging in again asks for a password" 200 "$(get -b "$jar" -c "$jar" "$base/auth/login" -L)"
check "as Keycloak's session is gone" grep -q 'name="password"' "$work/body"
is "logging out with no session is fine" "303 $base/" "$(get -X POST "$base/auth/logout") $(header location)"

# Stopping: it says it's stopping while it waits, then goes.
kill -TERM "$pid"
sleep 0.3
is "while it stops, it isn't ready" '503 stopping' "$(get "$base/readyz") $(json 'v["status"]')"
if wait "$pid"; then pass "and then it stops cleanly, with nothing leaked"; else fail "it stopped with an error"; tail -20 "$log"; fi
pid=
check "nothing for the sanitizers" bash -c "! grep -qE 'AddressSanitizer|LeakSanitizer|runtime error' $work/log.*"

# And that Keycloak fitted.
if [ -n "${KEYCLOAK_CONTAINER:-}" ]; then
    is "Keycloak wasn't killed for memory" false "$(docker inspect --format '{{.State.OOMKilled}}' "$KEYCLOAK_CONTAINER")"
    is "Keycloak's limits are what they should be" "1073741824 1073741824 2000000000" "$(docker inspect --format '{{.HostConfig.Memory}} {{.HostConfig.MemorySwap}} {{.HostConfig.NanoCpus}}' "$KEYCLOAK_CONTAINER")"
    pass "Keycloak ended at $(docker stats --no-stream --format '{{.MemUsage}}' "$KEYCLOAK_CONTAINER")"
fi

if [ "$failures" -gt 0 ]; then
    echo "FAILED spa: $failures"
    exit 1
fi
echo "ok spa"
