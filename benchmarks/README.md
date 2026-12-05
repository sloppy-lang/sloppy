# Benchmarks

Programs and scripts that measure what something in Sloppy costs, mostly beside the same work in C or another language. Past results are in sloppy-dev's [`measurements/benchmarks`](../../sloppy-dev/measurements/benchmarks/).

Each script says at its top what it needs, and runs from any directory. Most use `compiler/build/sloppy`, or the compiler `SLOPPY` names. `gzip/e2e` wants `compiler/build/sloppy-fast`, and `http` builds a release compiler of its own from this checkout, or from `COMPILER`. Most pin their work to cores numbered for a 24-thread machine, and name the variables that move them. Some need Docker, and say so. `compiler/test.sh` runs none of them.

| Directory | What it measures | How to run it |
|---|---|---|
| `cache` | Hits a second from `import std/cache`, on one core and on eight, beside a `SharedMap` | `benchmarks/cache/run.sh [MILLIONS_PER_CORE] [KEYS]` |
| `decimal` | `Decimal` in arithmetic and through SQL, beside Java's `BigDecimal` and Python's `decimal` where they're installed | `benchmarks/decimal/run.sh`; `PG=1` adds PostgreSQL in Docker, and `ALLOCATIONS=1` counts objects made, under gdb |
| [`gzip`](gzip/README.md) | `gzip.Compressor` against zlib, zlib-ng and libdeflate, and a server streaming gzipped JSON against Node, Bun and Go | `benchmarks/gzip/run.sh [PIECE_BYTES] [ROUNDS]`, and `benchmarks/gzip/e2e/run.sh [ROWS] [ROUNDS]` for the servers |
| [`http`](http/README.md) | The same small HTTP server in Sloppy, C, Go, Rust, Zig, Bun and Node under the same load, and the HTTP client over HTTP/1.1 and HTTP/2 | `benchmarks/http/run.sh` (about 45 minutes; `RUNS=1 SECS=3` for a quick look), and `benchmarks/http/client/run.sh` and `h2.sh` for the client |
| `io` | Where a request's and a file system call's time goes, for each way of asking the kernel | `BUILD=dir benchmarks/io/run.sh`, about 15 minutes; it needs liburing for the experiments it borrows from `http` |
| `json` | Writing and reading JSON, for a record with a list and for unions | `sloppy run --release benchmarks/json/format.slop`, and `unions.slop`. Neither compiles now: they call `json.__read`, `json.__encode`, `json.__from` and `__marshal`, which a program can't reach |
| `log` | A call of `import std/log` when it's off and when it's on, and a task switch | `sloppy build --release -o build/log benchmarks/log/log.slop`, then the commands in its header; `task_switch.slop` the same way |
| `loops` | Loops as programs write them, each over a million items | `sloppy test --bench benchmarks/loops/loops.slop`; `sloppy loops benchmarks/loops/loops.slop` says which clang vectorized |
| `otel` | `import std/otel` per call, per request under `ab -k`, and in size, against plain programs | `benchmarks/otel/run.sh`; it needs `ab` |
| `s3` | The S3 client's throughput on loopback, against a sink and MinIO in Docker, beside curl and a C client | `benchmarks/s3/run.sh [ROUNDS]`; `SECTIONS` picks parts |
| `sendfile` | Serving 1 MB and 100 MB files with `.static`, and a 100 MB `fetch.fromFile` upload, over plain TCP or TLS | `BUILD=dir benchmarks/sendfile/run.sh [ROUNDS]`; `TLS=1` for TLS |
| `soak` | Whether a long-running program keeps growing in memory or open files. `soak.slop` does HTTP, sockets, processes and file watching over and over | `benchmarks/soak/soak.sh MINUTES [PROGRAM ARGS...]` |
| `sql` | Inserting many rows with `values ${rows}` on PostgreSQL and SQLite, beside ways of doing it in C, and reading 100,000 rows of each common type | `benchmarks/sql/run.sh`, or `run.sh program`, `run.sh formats` or `run.sh c`, against `DATABASE_URL` or a PostgreSQL 17 in Docker |

`http` and `io` write their results to their own `results/`, which git ignores. The others print theirs.
