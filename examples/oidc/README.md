# Logging in with OpenID Connect

`main.slop` is a small server-side app that logs people in through Keycloak, with the authorization code flow, PKCE and sessions in memory. `import std/oidc` does the login and `import std/session` keeps the sessions. `sloppy doc oidc` and `sloppy doc session` describe them.

- `/` says who you are, or offers a link to log in
- `/login` goes to Keycloak
- `/callback` checks what comes back and starts a session
- `POST /logout` ends it, here and at Keycloak
- `POST /backchannel-logout` is where a provider can say a session has ended there, though this realm isn't set up to

## Running it

```sh
docker run -d --rm --name sloppy-oidc --memory 1g --memory-swap 1g --cpus 2 -p 127.0.0.1:18080:8080 \
  -e KC_BOOTSTRAP_ADMIN_USERNAME=admin -e KC_BOOTSTRAP_ADMIN_PASSWORD=admin -e JAVA_OPTS_KC_HEAP="-Xms64m -Xmx256m" \
  -v "$PWD/examples/oidc/realm.json:/opt/keycloak/data/import/realm.json:ro" \
  quay.io/keycloak/keycloak:26.7.4 start-dev --import-realm

ISSUER=http://127.0.0.1:18080/realms/sloppy CLIENT_ID=sloppy-example CLIENT_SECRET=not-a-secret-outside-this-file \
  sloppy run examples/oidc/main.slop
```

Then open <http://127.0.0.1:8000> and log in as `ada`, with the password `lovelace`. Use `127.0.0.1`, not `localhost`, as it's the address the realm allows as a redirect. `docker rm -f sloppy-oidc` stops Keycloak.

`PORT` sets where it listens (`0` for any free port), `BASE_URL` where a browser finds it, and `SESSION_SECONDS` how long a session lasts.

`oidc.discover` refuses an issuer that isn't `https://`, apart from `http://127.0.0.1:`, which is how it runs here.

## What's checked

On the ID token, with 30 s of leeway on times:

- its signature, by `import std/jwt`, against the issuer's keys
- `iss` is the issuer from discovery
- this client is in `aud`, and if there are several, `azp` is this client
- `exp` is present and hasn't passed
- `nbf` and `iat` aren't in the future
- `nonce` is what this browser's login sent

`state` must match this browser's `login` cookie. The session is a random id in an `HttpOnly`, `SameSite=Lax` cookie, and the tokens stay on the server. An access token about to run out is refreshed first. If Keycloak refuses that, the session ends here too.

Sessions are in this process's memory, so they're lost on a restart. [`examples/spa`](../spa/README.md) keeps them in PostgreSQL.

## Testing it

`compiler/test_oidc.sh` does all of this with `curl` in place of a browser, along with attacks someone might try. It needs Docker.
