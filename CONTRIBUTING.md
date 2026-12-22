# Contributing

How to build the Sloppy compiler, run its tests, and find your way around its source. [compiler/docs/internals.md](compiler/docs/internals.md) is how the compiler works inside. The language and its libraries are on the site, in [site/src/content/docs](site/src/content/docs).

Commands and paths here are from `compiler/`, unless they say otherwise.

## Where to start

Read these first:

1. `docs/internals.md`: how the compiler works inside, from a file to a program.
2. `src/check.odin`: the checker. It decides what's allowed and what each type is inferred to be, and it reports most of the errors `sloppy check` prints.
3. `src/codegen.odin`: the code generator, which turns the checked tree into C. What a strict build needs of it is in files of its own: liveness and ownership in `src/ownership.odin`, instances in `src/instances.odin`, type layout in `src/types_layout.odin`, and the generator's state in `src/gen_state.odin`.
4. `runtime/sloppy.h`: what every generated program links against: objects, strings and the checks the language promises. `sloppy.c` is the rest of it, and `tasks.h` the scheduler.
5. `src/libraries.odin`: the table of what `import std/NAME` brings in, with each library's C and the packages it asks `pkg-config` for. The library itself is `lib/NAME.slop`, beside its C, and one nested under another's, as `queue/admin`, is `lib/queue_admin.slop`.

## Building the compiler

```sh
sql/deps.sh                                  # once: builds PostgreSQL's parser and SQLite into sql/lib
mkdir -p build
odin build src -out:build/sloppy -debug      # while changing the compiler
kit/build.sh                                 # the kit builds take by default, into build/kit; test.sh runs it too
build/sloppy check file.slop                 # the compiler you built, not the one on your PATH
./test.sh
```

It needs Odin `dev-2026-10` or newer. `sql/deps.sh` needs `curl`, `unzip` and `openssl`. The tests take clang 18 with lld, gcc 13 and OpenSSL 3.0 as the oldest, which is what GitHub's Ubuntu 24.04 runner has (`.github/actions/setup`). `tests/crypto/passwords.slop` needs OpenSSL 3.2, and is skipped with an older one.

There are two ways to build it:

- `-debug` is for changing the compiler, and it's what `test.sh` builds. It warns when the runtime, a library or the prelude on disk differs from what's built into it. It also stops where a release build would quietly compile a split C file again with every type in full, so a missed case is found.
- `-o:speed -use-separate-modules` is a faster compiler, for day-to-day use or for timing builds. Add `-define:SLOPPY_COMMIT=g$(git rev-parse --short HEAD)` to set what `sloppy version` says.

**The kit** is what `--backend native` and `--backend llvm` build programs with, on Linux, with glibc or musl, and so what a build given no backend builds with there: `kit/native.so` and `kit/llvm.so`, the two writers, built from `kit/native.cpp` and `kit/llvm.cpp`, and `runtime/`, the runtime and the libraries' C compiled for this machine by `kit/prepare.py`. A compiler in `build/` finds it in `build/kit`. `kit/build.sh` builds only what changed since it last ran; the first time takes about a minute on three cores, and `--no-sanitizers` leaves out the ASan and TSan runtimes. It needs `python3`, a C++ compiler, clang, and `llvm-config` from the same LLVM version as clang. On ARM64 there's only `llvm.so`, which writes debug builds too. A compiler built after a change to the runtime's or a library's C refuses a kit built before it, and says to run `kit/build.sh`. Without a kit, a build given no backend goes through C and says so on stderr, which a test comparing stderr sees.

**Which path the tests take.** `test.sh` builds the kit after the compiler, so what the suite builds without `--backend` is strict, as a user's build is, in the compiler's own tests and the steps `STRICT_STEPS` in `test.sh` names; the other steps are held on the C path with `SLOPPY_BACKEND=c` until each passes strictly, and run by hand they want the same. The C path is tested where a test asks for it: `emit-c`, a Mac as `--target`, `loops`, the program only `--backend c` builds (`extern_symbols`, whose C names are reserved by design), and the checks that compare both backends by name. What's only about it says `goes with the C path` in a comment above, and why, so a search for those words finds what to delete with the C generator. With `SLOPPY_NO_C=1`, which refuses the C path, the parts of a test or a script marked so aren't run, and a compiler test marked whole fails. The lab's gate compares every program in `tests/run` built both ways.

**A new checkout or worktree:** `sql/lib`'s archives and `build/` aren't in git. Run `sql/deps.sh`, or copy `libpg_query.a`, `libpg_query_runtime.a`, `libsqlite3.a`, `.tag` and `.sqlite-tag` from another checkout's `compiler/sql/lib`. Then `mkdir -p build`.

**For other machines:** `release.sh` builds the compiler for Linux and macOS, on x86-64 and ARM64, into `build/release`. It needs zig as well as Odin. The one for Alpine, `x86_64-linux-musl`, comes out of the Dockerfile instead, with its kit. Only the build this machine can run is tried, so check the others with `sloppy version` and a program on the machine they're for.

**As WebAssembly:** `./build_wasm.sh` builds `build/sloppy.wasm`. See [The compiler as WebAssembly](compiler/docs/internals.md#the-compiler-as-webassembly).

## On a Mac

From a clean Apple Silicon machine with Homebrew:

```sh
xcode-select --install                      # the SDK and its headers
brew install odin llvm pkgconf sdl3 sdl3_ttf coreutils bash openssl@3
export PATH="$(brew --prefix llvm)/bin:$(brew --prefix coreutils)/libexec/gnubin:$PATH"   # for #embed, and for the tests' `timeout`
export PKG_CONFIG_PATH="$(brew --prefix openssl@3)/lib/pkgconfig:$PKG_CONFIG_PATH"       # Homebrew keeps OpenSSL out of the usual place
git clone https://github.com/sloppy-lang/sloppy.git && cd sloppy/compiler
sql/deps.sh
mkdir -p build
odin build src -out:build/sloppy -o:speed -use-separate-modules
build/sloppy run ../examples/window/window.slop
./test.sh
```

The window should have a title bar, a corner to drag, and text as sharp as the rest of the display. What differs there for a program is on the [install page](site/src/content/docs/install.mdx).

No test runs on a Mac by itself. On Linux, `test.sh` builds for macOS in `tests/cross` and, where there's zig, `tests/vector`, but runs none of it. So code that's only for macOS is tested by hand, with the steps above.

## Files

| File | What it does |
|---|---|
| `src/lexer.odin`, `parser.odin`, `ast.odin` | Text to tokens, tokens to the syntax tree, recovering after mistakes |
| `src/types.odin` | How types are represented |
| `src/check.odin` | Declarations, inference, patterns and exhaustiveness |
| `src/diagnostics.odin` | Error messages with the source line |
| `src/codegen.odin` | C generation, and the build that mixes C with the strict lowering |
| `src/gen_state.odin`, `gen_types.odin` | The generator's state, `g` and each thread's `gf`, which the strict lowering works through too |
| `src/ownership.odin`, `instances.odin`, `types_*.odin`, `conversions.odin`, `shown_values.odin` and the rest moved out of codegen.odin | Liveness and ownership, instances, interned types and their layouts, and the rest that the strict lowering and the C generator share |
| `src/lowering_driver.odin`, `lowering_support.odin` | The strict build's passes, and what the lowering asks of the generator's state |
| `src/c_files.odin` | A build's C split into files, so an edit recompiles only the files it changed |
| `src/c_errors.odin` | What the compiler says of a C compiler's or a linker's error before their own lines |
| `src/main.odin`, `program.odin` | The command line, loading a program, and running the C compiler |
| `src/backend_kit.odin`, `backend_kit_prepare.odin` | `--backend`, finding the kit, and preparing a package's own C for `native` and `llvm` |
| `src/backend_lab_*.odin` | Lowering a checked program to the compiler's own IR, and writing it with the kit's writers |
| `kit/` | The writers, `native.cpp` and `llvm.cpp`, with the IR they read in `lab.h`, and what builds the kit: `build.sh` and `prepare.py` |
| `src/packages.odin` | Finding packages, what each shows, and what a name in a file can mean |
| `src/libraries.odin` | What `import` can name, and the cache of compiled C |
| `src/cache.odin` | The cache, its locks and pruning |
| `src/prelude.slop` | What every file can see, but for what `IMPORTED_NAMES` in `src/packages.odin` keeps behind an import |
| `src/sql_lower.odin`, `prelude_sql.slop`, `prelude_pg.slop`, `prelude_sqlite.slop` | `db.sql { ... }` turned into generated functions, and what they call |
| `src/marshal_lower.odin` | A `Marshal` type's `__marshal`, `__unmarshal` and the rest, written as Sloppy |
| `src/derived_lower.odin` | `view` and `changes` types, each made an ordinary record |
| `src/comptime.odin`, `paths.odin`, `mapped.odin`, `rule_asks.odin`, `rule_runner.odin` | `inline for`, `@` paths, packages made at build time, and `where` rules run at build time |
| `src/format.odin`, `lint.odin`, `fix.odin`, `habits.odin` | `sloppy fmt`, `lint`, `fix`, and what people write from other languages |
| `src/query_index.odin`, `query.odin`, `complete.odin`, `lsp.odin` | What an editor asks, and `sloppy lsp` |
| `src/doc.odin`, `help.odin` | `sloppy doc`, `sloppy reference` and `sloppy help` |
| `src/watch.odin` | `--watch` for `run` and `test` |
| `src/processes.odin` | `run_child`, which everything the compiler starts goes through |
| `src/install.odin`, `vendor.odin` | `sloppy install`, and reading a dependency from `vendor` |
| `src/test_*.odin` | `sloppy test`: the fixture broker, layers, reports, `--watch` selection and `--since` |
| `src/wasi_*.odin` | The compiler as WebAssembly |
| `src/*_test.odin` | The compiler's own tests |
| `runtime/sloppy.c`, `.h` | Objects, strings and checks |
| `runtime/tasks.c`, `.h` | The scheduler, channels, reactor and blocking pool |
| `runtime/sloppy_pg.h`, `sloppy_sqlite.h`, `sloppy_db.h` | The database drivers, and what they share |
| `lib/` | What `import std/NAME` brings in: `NAME.slop`, with its C beside it as `NAME.c` or `sl_NAME.c`. A file such as `http_otel.slop` is what one library adds in a program that imports another |
| `sql/` | The SQL analyzer, with its unit tests, `deps.sh`, and [`real_server`](compiler/sql/real_server/README.md), which checks it against real databases |
| `tests/` | The tests: see below |

## Tests

`./test.sh` runs everything but the apps' own tests. It goes on past a failure and lists every failure at the end. Each step's output goes to `build/steps/NAME.log`.

- `./test.sh --quick` leaves out the sweeps through broken code, the servers, the apps and the programs that wait on purpose. Use it while changing something.
- `./test.sh --only a,b` runs only those compiler tests.
- `./test.sh --lanes a,b` runs only those lanes of `LANES` in `test.sh`, or `sweeps`. The Nightly runs a few lanes on each runner.
- `./test.sh --changed` runs the steps that your changes touch since this branch left master, or since `--changed BASE`. It prints which steps it chose and why. The map from paths to steps is `CHANGED` in `test.sh`. `./test.sh --which PATH...` shows what it would choose.
- `./test.sh --all` runs the apps' tests too.
- `SLOPPY_TEST_JOBS=1` runs the programs in `tests/run` one at a time.

### What to run for a change

Run `./test.sh --quick`, then the step that covers your change, which can run on its own: for example `tests/fetch/test.sh` or `examples/gallery/test.sh`. `./test.sh --changed` runs every step the change touches. Before landing, `./test.sh --all` has to pass, plus `./test_alpine.sh --suite` if C that musl compiles changed.

These scripts aren't part of `test.sh`, as they need Docker or a server. Each says `SKIPPED` without it:

| Script | What it runs against |
|---|---|
| `./test_sql.sh` | PostgreSQL, in a throwaway container unless `DATABASE_URL` is set |
| `./test_alpine.sh` | The Alpine image; `--suite` also runs the compiler's tests there |
| `./test_containers.sh` | The real `docker`, where `tests/container` uses a fake |
| `./test_oidc.sh` | `examples/oidc` and a real Keycloak. `KEYCLOAK_URL` uses one already running |
| `./test_otel.sh` | A real OpenTelemetry Collector |
| `./test_mail.sh` | Mailpit |
| `./test_spa.sh` | `examples/spa`, Keycloak and PostgreSQL |

`tests/grpc/test.sh` also tests against grpc-go and grpcurl once `tests/grpc/real/deps.sh` has fetched them, which needs `go` 1.26 or later and `protoc`. Without them, those parts say `SKIPPED`.

The site's build (`bun run build` in `site/`) checks its samples and library pages against the compiler. It isn't part of `test.sh`, as it needs bun. `site/tests/lists.sh` is: each package needs a shelf in `site/src/shelves.ts`, and each prelude type a part in `site/src/names.ts`.

### On GitHub

The workflows are in `.github/workflows`, and `.github/actions/setup` sets up a runner the way this file says to set up a machine.

| Workflow | When | What |
|---|---|---|
| `test.yml` | Each pull request and push to master | `./test.sh --quick` |
| `nightly.yml` | Each night master has moved, or by hand | `./test.sh`, its lanes shared out over four runners with `--lanes`, and `./test_alpine.sh --suite` |
| `image.yml` | A push to master or a `v*` tag that changes what's in the image | The Dockerfile's `build` stage, as `ghcr.io/sloppy-lang/sloppy`, for x86-64 and ARM64 |
| `site.yml` | A push to master, and a pull request, that changes the site or the compiler | The site, built and checked. From master, it's deployed to Cloudflare, as a Worker with only static assets |
| `release.yml` | A `v*` tag, each night master has moved, or by hand | `release.sh`, each binary run on a machine of its kind, then a draft release for the tag or the `nightly` prerelease |

Each test job keeps its results and logs as an artifact of its run.

### Writing tests

- `tests/ok/`: programs that must check with no errors. Their `test` blocks run too.
- `tests/err/`: programs with `// error: text` on each line that must get that error, and no other line may get one. Write `// error: one // error: two` for two errors, and ``// error `x`: text`` when it must underline exactly `x`.
- `tests/run/`: programs with `// expect: text` for each line of output. They build and run under ASan and UBSan with leak checking.
- In those three, a directory of `.slop` files is one program.
- `tests/projects/`: projects whose mistakes are in another package, which `check_test.odin` looks at one by one.
- `tests/NAME/test.sh`: a step of its own.

Every script in `tests/`, `examples/*/test.sh` and `benchmarks/http/` starts with `tests/guard.sh`. It gives the script a time limit, keeps it away from the real desktop, and fails it if it leaves anything running. A script answers only for what it started. `run_under_fixture` in `tests/lib.sh` runs a bash script inside a `sloppy test` program whose fixtures start what it needs, as `test_sql.sh` does.

A full run shares a busy machine at `nice -n 19`, so a check has to pass under load:

- Wait for something you can see, such as a line giving a server's port, a file a child writes, or bytes in a socket. Never sleep. Empty a polled file before whatever writes it starts.
- Time only what's being measured. A thread waiting for a CPU doesn't count: read `/proc/thread-self/schedstat`.
- A `tests/run` program whose output is wrong shows its stderr, as it may not fail again.

A ` ```slop ` sample in `compiler/docs/language.md`, `compiler/docs/grammar.md`, `compiler/docs/internals.md` or this file is compiled by `test.sh`, alone. One marked ` ```ts ` is a sketch. `samples_in_documents_compile` in `src/doc_test.odin` lists the files. A ` ```slop ` fence in a library's comment is compiled too, as a user of the library would write it, so put its imports first. An indented sample there is a sketch.

### Mutation checks

`tests/mutate.sh` checks that a test notices a bug, by putting one in. `tests/mutate_test.sh` tests it.

- It works on a private copy of the repository, so nothing real changes.
- It runs the test once with no bug, and stops if that fails.
- Then it applies and runs each mutant alone, under `timeout -k`, in its own process group. It fails if a mutant survives, can't be applied, or leaves anything running. One that hangs counts as caught.
- Each line of the list is a name, a file path from the repository root, the text to change and what to change it to, separated by tabs. The text has to be in the file exactly once.

```
printf 'no grace\tcompiler/src/processes.odin\tposix.kill(-pid, .SIGKILL)\t\n' > mutants.tsv
tests/mutate.sh --timeout 900 mutants.tsv -- bash -c 'cd compiler && mkdir -p build && odin build src -out:build/sloppy -debug && tests/processes/test.sh'
```

Many steps keep their list as `tests/NAME/mutants.tsv`. Don't run several at once, as each compiles and tests a lot. Anything that can change the desktop needs its `PATH` cut down to fakes, as `examples/gallery/test.sh` does.
