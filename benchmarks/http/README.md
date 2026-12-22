# HTTP benchmarks

The same small app in Sloppy, plain C, Go, Rust, Zig, Bun and Node, under the same load on the same pinned cores. Past results are in sloppy-dev's [`measurements/benchmarks/http`](../../../sloppy-dev/measurements/benchmarks/http/README.md).

## The app

| Route | What it does |
|---|---|
| `GET /plaintext` | `Hello, World!` |
| `GET /json` | `{"message":"Hello, World!"}` |
| `GET /users/:id` | `{"id":"42"}`, from the path |
| `POST /echo` | Sends back a 512-byte body |
| `POST /work` | A body of 32 lines of `sku,quantity,cents` ([`work-body.txt`](work-body.txt)). Four passes of a 32-bit FNV-1a checksum over it, then each line split and parsed, added up by SKU in a hash table, sorted by total and then SKU, and written out as JSON by hand. `run.sh` stops if a server's answer differs from the others', byte for byte |

`/work` is the same steps in each language, with that language's standard hash table and sort. C has neither, so it searches a small array and uses `qsort`. Zig uses an arena per request.

| Server | Source | HTTP implementation |
|---|---|---|
| Sloppy | [`sloppy/server.slop`](sloppy/server.slop), `--release` | Sockets and parser in C, routing and handlers in C generated from Sloppy. One thread, epoll |
| `sloppy-mp` | The same, with `REUSEPORT=1`, which is `workers: http.cores()` | One thread per core, each with its own `SO_REUSEPORT` socket |
| C | [`c/server.c`](c/server.c), clang `-O2` | The ceiling, not a real server. One thread, epoll, no request validation, no timeouts, nothing over 4 KiB |
| Go | [`go/server.go`](go/server.go), `net/http` | Standard library only. A goroutine per connection |
| Rust | [`rust/src/main.rs`](rust/src/main.rs), `cargo --release` | `std::net` with a blocking thread per connection and a small parser. Not hyper or tokio, which would have to be downloaded |
| Zig 0.15.2 | [`zig/server.zig`](zig/server.zig), `-OReleaseFast` | `std.http.Server`, with a blocking thread per connection and a 256 KiB stack |
| Bun | [`bun/server.ts`](bun/server.ts), `Bun.serve` with `routes` | Native HTTP layer and router, with handlers in JS |
| Node | [`node/server.mjs`](node/server.mjs), `node:http` | llhttp and libuv, with much of the HTTP layer in JS |
| `c-mp`, `bun-mp` | The same, with `REUSEPORT=1` | One process per core, sharing the port with `SO_REUSEPORT` |
| `node-mp` | [`node/cluster.mjs`](node/cluster.mjs) | `node:cluster`, one worker per core |

## How it's measured

- **Pinning:** each server on core 16, and the load generator on cores 18-21. Runs on more than one core use other layouts, which `run.sh` names.
- **Connections:** 64 and 256 on one core, and 64 on more than one.
- **Runs:** each combination 3 times, each with a new server process, 2 s of warm-up and then 8 s measured. The tables show the median and the range.
- **Limits:** every server runs under `prlimit --as=4G`.
- **Load:** [`loadgen.c`](loadgen.c), a small epoll client. It keeps a fixed number of keep-alive connections, and each sends its next request as soon as the last answer is in. Anything but a 200 with a `Content-Length` is an error. The load is closed-loop, as with `wrk`.
- **Peak RSS** is `VmHWM`, added up over a server's processes. **Startup** is the time from `exec` to the first good answer, 10 times.
- **Earlier builds:** `VERSIONS=dir` lets `ONE_CORE` name `sloppy-at-NAME` for `dir/server-NAME`, so builds take turns within a round. `RESULTS=dir` keeps a run apart from `results/`.
- **Without sockets:** [`micro/`](micro/) has the `/work` handler alone, and in pieces, in Sloppy and Rust, and whole in C. Each takes a file and a count, and prints nanoseconds per call.

## TLS

[`tls.sh`](tls.sh) runs each server with and without TLS, taking turns, with 64 keep-alive connections. Every server uses TLS 1.3, ECDSA P-256, X25519, AES-128-GCM and ALPN `http/1.1`. Rust and Zig are left out, as neither has a TLS server in its standard library.

## The client

[`client/run.sh`](client/run.sh) measures `import std/fetch` against the benchmark server's `/plaintext`, beside `curl` and `ab`. [`client/h2.sh`](client/h2.sh) has it ask one server for many small responses over HTTP/1.1 and over HTTP/2.

## Running it

```sh
cd benchmarks/http
./run.sh                 # about 45 minutes: writes results/runs.tsv, build.tsv, startup.tsv and tables.md
./report.sh              # the tables again, from those files
./sanity.sh              # the load generator against ab, and a server with a known delay
./syscalls.sh            # system calls and context switches per request, on short separate runs
./profile.sh /plaintext 64            # the Sloppy server's profile
SERVER=c ./profile.sh /plaintext 64   # the C server's
./profile.sh /work 64                 # the Sloppy server's, doing some work
./tls.sh                 # TLS against plain, handshakes and memory, in about 40 minutes, into results/tls.tsv

# The experiments, on a copy of the compiler of 2 November 2026, which the patch is for:
cp -r ../../compiler build/exp-compiler
patch -d build/exp-compiler -p2 <experiments/sloppy.patch
(cd build/exp-compiler && odin build src -out:build/sloppy-exp -o:speed)
COMPILER=$PWD/build/exp-compiler experiments/run.sh variants counts scaling placement pipeline tls
```

It needs `odin`, `clang`, `go`, `cargo`, `bun`, `node`, `ab`, `ss` and `taskset`, and a Zig 0.15.2, named by `ZIG=` or already fetched by anyzig. The experiments also need `liburing` and `openssl`. It downloads nothing: a server whose toolchain isn't there is skipped, and says so.

It uses cores 16-23 and ports 18081-18093 on 127.0.0.1. It stops if less than 15 GiB of memory is free or a port is taken. `BUILD=dir` puts every binary and cache there instead of `./build`, and `COMPILER=dir` builds another compiler. For a short look, run `RUNS=1 SECS=3 ./run.sh`. On a shared machine, start it as `taskset -c 16-23 systemd-run --user --scope --quiet -p MemoryMax=12G -p MemorySwapMax=0 ./run.sh`.
