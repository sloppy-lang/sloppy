# Chat

A chat room for anyone who can reach it. `main.slop` is the server, and `web/` is a [Solid 2](https://www.solidjs.com) page that gets its types from the server's OpenAPI document. There's no login and no database, so each process has a room of its own, and messages are lost when it stops.

## Running it

```sh
cd examples/chat/web
bun install --frozen-lockfile   # its packages, once
SLOPPY=sloppy bun run types     # the server writes its document, and openapi-typescript makes src/api.d.ts of it
bun run build                   # into web/dist
cd ..
sloppy run main.slop            # from here, as it serves web/dist, on http://127.0.0.1:8000
```

Then open <http://127.0.0.1:8000> in two windows. `PORT` sets where it listens, with `0` for any free port.

While working on it, `bun run dev` in `web/` serves the page with Vite and passes `/api` on to the server, so an edit to the page needs no build. `sloppy run --watch main.slop` restarts the server on each change, and the page reconnects.

## Testing it

`test.sh` runs the server, with curl as its clients. If `web/node_modules` is there, it also makes the types, typechecks and builds the page. It doesn't open a browser.
