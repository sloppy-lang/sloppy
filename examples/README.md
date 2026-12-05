# Examples

Small programs written in Sloppy, each showing a part of the language and its libraries. `gallery`, `otel` and `window` say what they are in a comment at the top of their main file. The others have a `README.md`.

The commands below run from the top of the repository, with the `sloppy` that `install.sh` put on your `PATH`. Each `test.sh` uses `compiler/build/sloppy` instead, or whatever `SLOPPY` names. `compiler/test.sh` runs the `test.sh` of `chat`, and with `--all` those of `gallery` and `window` too. The others need Docker.

| Example | What it shows | Run it | Its tests |
|---|---|---|---|
| [`chat`](chat/README.md) | A chat room: an HTTP server with an event stream, and a Solid page that takes its types from the server's OpenAPI document | Build the page in `web/` with `bun` as its README says, then `cd examples/chat && sloppy run main.slop` | `examples/chat/test.sh` |
| [`events`](events/README.md) | Events on a queue in your own PostgreSQL, read by any number of consumers, as a library on `import std/queue` | `cd examples/events && DATABASE_URL=... sloppy run demo` | `examples/events/test.sh`, against `DATABASE_URL` or a PostgreSQL it starts in Docker |
| `gallery` | Every Gooey component on a desktop's surfaces: a bar, popups and a panel that grows with what's in it. It only runs commands that read | `sloppy run examples/gallery/gallery.slop` | `examples/gallery/test.sh`, Linux only |
| [`oidc`](oidc/README.md) | Logging in through Keycloak with OpenID Connect, with `import std/oidc` and sessions | Start Keycloak as its README says, then `sloppy run examples/oidc/main.slop` with `ISSUER`, `CLIENT_ID` and `CLIENT_SECRET` set | `compiler/test_oidc.sh`, which needs Docker |
| `otel` | A server that sends its traces, metrics and logs to an OpenTelemetry Collector | `examples/otel/see.sh` runs it against a Collector in Docker and shows what it got | None of its own |
| [`redis`](redis/README.md) | A Redis client written on `import std/net` and `import std/binary` | A library: another project depends on it with `deps` | `examples/redis/test.sh`, which needs Docker |
| [`spa`](spa/README.md) | A board of cards behind a Keycloak login, as a single-page app: a Sloppy server, a Solid page built by Vite, and another service that calls it with a token | Start PostgreSQL and Keycloak, then the server and the page, as its README says | `compiler/test_spa.sh`, which needs Docker; `compiler/test.sh` only checks it |
| `window` | A plain window with a title bar, a button and a field: the first thing to try on a new machine | `sloppy run examples/window/window.slop` | `examples/window/test.sh` |

Most `test.sh` scripts take `--bless` to write their pictures again. Look at every picture before keeping it.

Whole apps written in Sloppy, such as dbui, the editor and the desktop tools, are in repositories of their own.
