# A board, as a single-page app

A board of cards with owners, behind a Keycloak login. Anyone logged in sees the board and adds cards. Only a card's owner ticks it off or renames it, and only someone with the realm role `board-admin` removes one. Another service can read the board with a token of its own.

- `web/` is the page, in [Solid 2](https://www.solidjs.com), built by Vite. Its types come from the server's OpenAPI document, through `openapi-typescript`, and it calls the API with `openapi-fetch`.
- `src/` is the server: `main.slop` has the settings and the routes, `cards.slop` the board, `auth.slop` who's asking and their roles, and `page.slop` the page with its first data in it. The login itself is `import std/oidc`, and its sessions are `import std/session`'s: `sloppy doc oidc` and `sloppy doc session` describe them.
- `service.slop` is the other service: it gets a token by the client credentials grant and reads the board with `fetch`.
- `realm.json` is Keycloak's side: the `spa` client for the server, `spa-service` for the other service, and the users `ada` (password `lovelace`, a `board-admin`) and `grace` (`hopper`).

## Running it

Start Keycloak and PostgreSQL, each with limits. Keycloak shares this machine's network, on loopback only, so it can post back-channel logouts to the server:

```sh
cd examples/spa
docker run -d --rm --name spa-postgres --memory 512m --memory-swap 512m --cpus 1 -p 127.0.0.1:15433:5432 -e POSTGRES_PASSWORD=postgres postgres:17-alpine
docker run -d --rm --name spa-keycloak --network host --memory 1g --memory-swap 1g --cpus 2 \
  -e KC_BOOTSTRAP_ADMIN_USERNAME=admin -e KC_BOOTSTRAP_ADMIN_PASSWORD=admin -e JAVA_OPTS_KC_HEAP="-Xms64m -Xmx256m" \
  -v "$PWD/realm.json:/opt/keycloak/data/import/realm.json:ro" \
  quay.io/keycloak/keycloak:26.7.4 start-dev --import-realm --http-host=127.0.0.1 --http-port=18080
(cd web && bun install --frozen-lockfile)
```

Then, in two terminals:

```sh
SPA_BASE=http://127.0.0.1:5173 sloppy run --watch .   # the server, on 8000, started again on each change
cd web && bun run dev                                  # the page, on http://127.0.0.1:5173, with the API passed on to the server
```

Open <http://127.0.0.1:5173>. `SPA_BASE` is where the browser is, so Keycloak sends it back there. Vite passes `/api` and `/auth` on to the server, so the page, its API and its cookie are on one origin. `docker rm -f spa-keycloak spa-postgres` stops both.

Each time the server starts, it writes its OpenAPI document to `web/openapi.json` (`openapiFile` in `config/app.scoop`), and `bun run dev` makes `web/src/api.d.ts` from it. `bun run check` then says what in the page no longer fits. `bun run types` does the same without a server, as `sloppy run . openapi web/openapi.json` needs no settings, no Keycloak and no database.

## For release

`bun run build` makes `web/dist`, and `sloppy build --release -o board .` makes one binary with the page in it, from `build.files("../web/dist")` in `src/main.slop`. It serves the API, the page, `web/dist/assets` and the files from `web/public` at the root, all from memory. Assets are named by what's in them, so a browser keeps them for a year.

Every setting is also `SPA_` and its name, as `SPA_DATABASE` and `SPA_CLIENT_SECRET`, so `config/app.scoop` can be left out. With `SPA_BASE` set to an `https://` address, the cookies are `Secure`.

## The login

The server is the page's backend for Keycloak. `oidc.logins` does the authorization code flow with PKCE, and keeps the ID, access and refresh tokens in PostgreSQL through `session.database(pool)`. The browser only gets a session cookie: `HttpOnly`, `SameSite=Lax`, and `Secure` over HTTPS. `auth.slop` says what a session holds, a `User` with a name and roles, and where Keycloak keeps roles.

- **Refreshing:** an access token is refreshed 30 s before it runs out (`refreshBefore`). One request does that, and the session's others wait for it. If Keycloak refuses, the session ends here too. If Keycloak can't be reached, the session goes on and asks again in 30 s. A session ends after 30 minutes unused, or 8 hours in all.
- **The sessions' table** is the library's, `session_row`, made by `session.install(db)` beside the program's own `db.migrate()`.
- **Roles** come from the access token's `realm_access`, read by `provider.accessClaims` in `auth.slop`, at a login and at each refresh. `DELETE /api/cards/:id` needs `board-admin`.
- **Logging out** (`POST /auth/logout`) ends the session here, then sends the browser to Keycloak's end-session endpoint, which sends it back to the page.
- **Back-channel logout:** when a session ends at Keycloak, it posts a signed `logout_token` to `/auth/backchannel-logout`, which ends every session here with its `sid`.
- **Other services** call `/api/service/cards` with `Authorization: Bearer` and an access token for `spa-api` with the role `cards-reader`. `service.slop` shows one. A missing or bad token gets a 401 with `WWW-Authenticate`, as RFC 6750 asks.
- `/auth/login` is limited to 20 a minute for each client. `/livez` and `/readyz` say whether the server is up and whether its database answers. On SIGTERM it says it's stopping for 2 s, then finishes what's in hand.

## The first page

The server answers `/`, and any other path that isn't the API's, with Vite's `index.html` and the first page's data in place of its `<!--first-page-->`. `html.jsonScript` puts that in a `<script type="application/json">`, so the page draws the board with no second request. Vite's own server doesn't do this, so in development the page asks `/api/first-page` instead.

## Testing it

`compiler/test_spa.sh` runs the server, under ASan and UBSan, against a Keycloak and a PostgreSQL in containers it starts, with curl as the browser. It covers the login, ownership and roles, the first page, refreshing, logging out at both ends, back-channel logout, the bearer route and `service.slop`, refusing writes from other sites, the login limit and stopping. With `web/node_modules` there, it also makes the page's types, typechecks it and builds it. `compiler/test.sh` only checks the server and `service.slop`.
