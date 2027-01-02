# Contributing

How to build the Sloppy compiler, run its tests, and find your way around its source. [compiler/docs/internals.md](compiler/docs/internals.md) is how the compiler works inside. The language and its libraries are on the site, in [site/src/content/docs](site/src/content/docs).

Commands and paths here are from `compiler/`, unless they say otherwise.

## Where to start

Read these first:

1. `docs/internals.md`: how the compiler works inside, from a file to a program.
2. `src/check.odin`: the checker. It decides what's allowed and what each type is inferred to be, and it reports most of the errors `sloppy check` prints.
3. `src/lowering_driver.odin` and `src/backend_lab.odin`: a build's passes, and the lowering of the checked tree to the compiler's own IR, which the kit's writers make machine code of. What it asks about the program is in files of its own: liveness and ownership in `src/ownership.odin`, instances in `src/instances.odin`, type layout in `src/types_layout.odin`, and the state it all works through in `src/gen_state.odin`.
4. `rt/abi/abi.odin` and `rt/core/memory.odin`: the runtime, which every program is linked with. The first says how an object, a string and a list lie in memory, and the second where they come from and go back to. `rt/tasks` is the scheduler. [The runtime](compiler/docs/internals.md#the-runtime) says what to look out for when you change it.
5. `src/libraries.odin`: the table of what `import std/NAME` brings in. The library itself is `lib/NAME.slop`, which names the C beside it with `link`, as any package does. One nested under another's, as `queue/admin`, is `lib/queue_admin.slop`.

## Building the compiler

```sh
sql/deps.sh                                  # once: builds PostgreSQL's parser and SQLite into sql/lib
mkdir -p build
odin build src -out:build/sloppy -debug      # while changing the compiler
kit/build.sh                                 # what a build of a program needs, into build/kit; test.sh runs it too
build/sloppy check file.slop                 # the compiler you built, not the one on your PATH
./test.sh
```

It needs Odin `dev-2026-10` or newer. `sql/deps.sh` needs `curl`, `unzip` and `openssl`. The kit for the tests needs clang 20 or newer with `llvm-config` of the same version, which Ubuntu 24.04 hasn't got: `kit/llvm.sh DIR` fetches LLVM 22, and with `DIR/bin` first on the `PATH` and `KIT_LLVM=DIR`, `kit/build.sh` uses it, as GitHub's runners do (`.github/actions/setup`). The tests take OpenSSL 3.0 as the oldest. `tests/crypto/passwords.slop` needs OpenSSL 3.2, and is skipped with an older one.

There are two ways to build it:

- `-debug` is for changing the compiler, as it's built in a few seconds. It warns when the runtime, a library or the prelude on disk differs from what's built into it.
- `-o:speed -use-separate-modules` is a faster compiler, for day-to-day use or for timing builds. `test.sh` builds both the compiler and its tests this way, with `-debug` for its warning, except for `--only`, which needs them once. Add `-define:SLOPPY_COMMIT=g$(git rev-parse --short HEAD)` to set what `sloppy version` says.

**The kit** is what a program is built with, on Linux, with glibc or musl: `native.so` and `llvm.so`, the writers of machine code, and `runtime/`, which has the runtime and the libraries' C, compiled for this machine. The compiler itself makes that: the runtime with `kit/prepare`, which compiles its Odin, and the libraries' C with the code that prepares a program's own (`src/backend_kit_make.odin`, `src/backend_kit_std.odin`). So build the compiler first, and again after a change to the runtime or a library's C. A compiler in `build/` finds it in `build/kit`, and without one it checks programs and can't build them. `kit/build.sh` builds only what changed since it last ran; the first time takes about a minute on three cores, and `--no-sanitizers` leaves out the ASan and TSan runtimes. It needs Odin (`ODIN` says which), clang, and `pkg-config` with the development files of SQLite, libpq and OpenSSL. `llvm.so` needs clang++ and `llvm-config` from the same LLVM version as clang.

On x86-64, `native.so` writes ordinary debug builds and `--backend native --release`. That works even without `llvm.so`. LLVM is the default for `--release`, writes full debug information and sanitized builds, and is the only writer on ARM64. The test suite needs both writers on x86-64.

With `KIT_LLVM`, `llvm.so` also has lld and a clang for a package's own C in it (`kit/lld.cpp`, `kit/clang.cpp`), `KIT_LIBS=1` with `--target` adds the static libraries `kit/libs.sh` builds, which also needs `bison`, `flex` and `perl`, and `KIT_GOOEY=1` with `--target ARCH-linux-gnu` adds SDL and what draws text, for a desktop app, from `kit/gooey.sh`, which says what it needs. A release and the Docker image have all of these. OpenSSL's version is pinned in `kit/libs.sh`, and SDL's, FreeType's and the rest in `kit/gooey.sh`: a security fix takes a new pin and a new release, as programs built with the kit have it inside them. A compiler built after a change to the runtime or a library's C refuses a kit built before it, and says to run `kit/build.sh`.

**A new checkout or worktree:** `sql/lib`'s archives and `build/` aren't in git. Run `sql/deps.sh`, or copy `libpg_query.a`, `libpg_query_runtime.a`, `libsqlite3.a`, `.tag` and `.sqlite-tag` from another checkout's `compiler/sql/lib`. Then `mkdir -p build`.

**For other machines:** `release.sh` builds the compiler for Linux and macOS, on x86-64 and ARM64, into `build/release`. It needs zig as well as Odin. With `KIT_LLVM` the one for this machine has its kit too, which is how the Dockerfile makes the image to build programs in. The one for Alpine, `x86_64-linux-musl`, comes out of the Dockerfile's `archive` stage, with its kit. The macOS ones have no kit, so they check programs and can't build them. Only the build this machine can run is tried, so check the others with `sloppy version` and a program on the machine they're for.

**As WebAssembly:** `./build_wasm.sh` builds `build/sloppy.wasm`. See [The compiler as WebAssembly](compiler/docs/internals.md#the-compiler-as-webassembly).

## On a Mac

Building programs on a Mac isn't supported: there's no kit for one. The compiler builds there and checks, formats and answers an editor. From a clean Apple Silicon machine with Homebrew:

```sh
xcode-select --install                      # clang, the SDK and its headers
brew install odin
git clone https://github.com/sloppy-lang/sloppy.git && cd sloppy/compiler
sql/deps.sh
mkdir -p build
odin build src -out:build/sloppy -o:speed -use-separate-modules
build/sloppy check ../examples/window/window.slop
```

`test.sh` needs the kit, so it doesn't run there. `release.yml` tries the macOS archive on a Mac: `sloppy version`, a check, and that a build is refused.

## Files

| File | What it does |
|---|---|
| `src/lexer.odin`, `parser.odin`, `ast.odin` | Text to tokens, tokens to the syntax tree, recovering after mistakes |
| `src/types.odin` | How types are represented |
| `src/check.odin` | Declarations, inference, patterns and exhaustiveness |
| `src/diagnostics.odin` | Error messages with the source line |
| `src/gen_state.odin`, `gen_types.odin` | The state a build works through, `g` and each thread's `gf` |
| `src/ownership.odin`, `instances.odin`, `types_*.odin`, `conversions.odin`, `shown_values.odin` | Liveness and ownership, instances, interned types and their layouts, and the rest that the lowering asks for |
| `src/lowering_driver.odin`, `lowering_support.odin` | A build's passes, and what the lowering asks of the state |
| `src/c_errors.odin` | What the compiler says of clang's or a linker's error before their own lines |
| `src/main.odin`, `program.odin` | The command line, and loading a program |
| `src/backend_kit.odin`, `backend_kit_choose.odin` | Finding the kit, and `--backend` |
| `src/backend_kit_prepare.odin`, `backend_kit_std.odin` | Preparing a package's C with clang, for a build, and the libraries' for a kit |
| `src/backend_kit_make.odin` | Making a kit's runtime, for this machine or another target |
| `src/backend_lab_ir_linked.odin`, `backend_kit_objects.odin` | Which of the packages' C and libraries a program is linked with |
| `src/backend_lab_*.odin` | Lowering a checked program to the compiler's own IR, and writing it with the kit's writers |
| `kit/` | The IR the writers read (`lab.h`), LLVM (`llvm.cpp`) and what builds the kit: `build.sh`, and `prepare/` for the runtime's objects |
| `opt/` | Our own optimizer for that IR, which native releases use. `ir.odin` explains the form it works on, and `src/backend_lab_optimize.odin` how to run it before another writer |
| `opt/lab/` | Programs that test the optimizer and the kit's writers, mostly with random modules. The start of each one's `main.odin` says how to use it |
| `kit/x86_64/`, `kit/codegen/`, `kit/elf/` | Native debug and release builds, register allocation, parallel moves and the ELF layouts shared with the compiler |
| `src/packages.odin` | Finding packages, what each shows, and what a name in a file can mean |
| `src/libraries.odin` | What `import` can name |
| `src/cache.odin` | The cache, its locks and pruning |
| `src/prelude.slop` | What every file can see, but for what `IMPORTED_NAMES` in `src/packages.odin` keeps behind an import |
| `src/sql_lower.odin`, `prelude_sql.slop`, `prelude_pg.slop`, `prelude_sqlite.slop` | `db.sql { ... }` turned into generated functions, and what they call |
| `src/marshal_lower.odin` | A `Marshal` type's `__marshal`, `__unmarshal` and the rest, written as Sloppy |
| `src/derived_lower.odin` | `view` and `changes` types, each made an ordinary record |
| `src/comptime.odin`, `paths.odin`, `mapped.odin`, `rule_asks.odin`, `rule_runner.odin` | `inline for`, `@` paths, packages made at build time, and `where` rules run at build time |
| `src/format.odin`, `lint.odin`, `fix.odin`, `habits.odin` | `sloppy fmt`, `lint`, `fix`, and what people write from other languages |
| `src/lint_undone.odin`, `lint_waits.odin` | `write-not-undone` and `wait-in-transaction`, the lints that follow a whole program |
| `src/query_index.odin`, `query.odin`, `complete.odin`, `lsp.odin` | What an editor asks, and `sloppy lsp` |
| `src/doc.odin`, `help.odin` | `sloppy doc`, `sloppy reference` and `sloppy help` |
| `src/watch.odin` | `--watch` for `run` and `test` |
| `src/processes.odin` | `run_child`, which everything the compiler starts goes through |
| `src/install.odin`, `vendor.odin` | `sloppy install`, and reading a dependency from `vendor` |
| `src/test_*.odin` | `sloppy test`: the fixture broker, layers, reports, `--watch` selection and `--since` |
| `src/wasi_*.odin` | The compiler as WebAssembly |
| `src/*_test.odin` | The compiler's own tests |
| `rt/core/` | The runtime that every program has: objects, strings, lists, JSON, files and panics |
| `rt/tasks/` | The scheduler, channels, reactor and blocking pool |
| `rt/suite/`, `any/`, `counters/` | What a test program has: the runner, `any` and `--counters` |
| `rt/decimal/`, `unicode/`, `cut/`, `rules/` | What only some programs use |
| `rt/abi/`, `rt/libc/` | What the runtime shares with programs and with C, and what it uses of the C library |
| `runtime/sloppy.h`, `tasks.h` | The runtime as a library's C sees it |
| `lib/` | What `import std/NAME` brings in: `NAME.slop`, with its C beside it as `NAME.c` or `sl_NAME.c`. `sl_sqlite.c` and `sl_pg.c` are the database drivers, and `sl_sql.c` what they share. A file such as `http_otel.slop` is what one library adds in a program that imports another |
| `sql/` | The SQL analyzer, with its unit tests, `deps.sh`, and [`real_server`](compiler/sql/real_server/README.md), which checks it against real databases |
| `tests/` | The tests: see below |

## Tests

`./test.sh` leaves out the apps' own tests, and the steps that [have nothing new to test](#steps-that-are-left-out). It runs everything else, goes on past a failure and lists every failure at the end. Each step's output goes to `build/steps/NAME.log`.

- `./test.sh --quick` leaves out the sweeps through broken code, the servers, the apps and the programs that wait on purpose. Use it while changing something. It also checks that the compiler still compiles for WebAssembly.
- `./test.sh --only a,b` runs only those compiler tests.
- `./test.sh --lanes a,b` runs only those lanes of `LANES` in `test.sh`, or `sweeps`. The Nightly runs a few lanes on each runner.
- `./test.sh --changed` runs the steps that your changes touch since this branch left master, or since `--changed BASE`. It prints which steps it chose and why. The map from paths to steps is `CHANGED` in `test.sh`. `./test.sh --which PATH...` shows what it would choose.
- `./test.sh --all` runs every step, and the apps' tests once the rest is done.
- `SLOPPY_TEST_JOBS=1` runs the programs in `tests/run` one at a time.

One run goes at a time on a machine, whichever checkout it's in. Another waits for it, and says where it is. `--quick` and `--only` don't wait.

Runs share a cache of their own, `sloppy-tests` beside the `sloppy` that your builds use. What LLVM wrote is kept there by what it was made from, so the first run after a change to what the compiler writes takes longer than the next. It's safe to delete.

### Steps that are left out

Most of the libraries' steps build programs, run them and check what they do. If the programs are the same as when the step last passed, running them again shows nothing new, so `./test.sh` leaves the step out.

When one of these steps passes, `test.sh` saves each command that the step gave the compiler, with the messages and a hash of the program that came back. The next run gives the compiler the same commands. If every result is the same, and so are the step's own files, the step is skipped and its programs don't run. Its `SKIP` line says when and where it passed.

- A pass counts for two days, in every checkout on the machine. On a system that doesn't let you make user namespaces, it only counts in its own checkout.
- `./test.sh --all` runs these steps anyway, and so does the Nightly.
- `build/seen/NAME.differs` says which result was different, for each pass that was compared. If there's no such file, the step's own files or settings changed, or it hasn't passed in the last two days.
- All of them run after a change to how the compiler runs a program, which is in `src/main.odin` and `src/processes.odin`.
- `UNCHANGED` in `tests/unchanged.sh` lists these steps. All others always run. Only add a step if all its checks are about its programs and the compiler's messages.

### Steps that fail once

A test can fail only because the machine is busy. So at the end, `test.sh` runs the failed steps again, one at a time. From the `compiler` step, it runs only the tests that failed. If all of them pass this time, so does the run. It still lists them, and on GitHub as a warning.

The first failure can still be a real one, so read its output in `build/steps/NAME.first.log`. If more than five steps fail, none of them run again. The same goes for the compiler's tests.

### What to run for a change

Run `./test.sh --quick`, then the step that covers your change, which can run on its own: for example `tests/fetch/test.sh` or `examples/gallery/test.sh`. `./test.sh --changed` runs every step the change touches. Before landing, `./test.sh --all` has to pass, plus `./test_alpine.sh --suite` if you changed the runtime or a library's C, as both are also linked with musl.

For a change to the optimizer or a writer, run `odin test opt`, `odin test opt/lab`, `odin test kit/codegen` and `odin test kit/x86_64` from `compiler/`. On x86-64, `odin test opt/lab/runner` holds the runner to hand-written machine code. `kit/build.sh` followed by `tests/writers/test.sh` exercises the built writers. Then `build/lab/lab-random --ways native-release --seeds 1000-2000 --set LAB_OPT_CHECK=1` compares another thousand modules with the interpreter, checking the optimizer and register allocation too. The start of `opt/lab/random/main.odin` lists the options. [How native releases are written](compiler/docs/internals.md#native-releases) says what to look at.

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
| `nightly.yml` | Each night master has moved, or by hand | `./test.sh --all` without the apps, its lanes shared out over four runners with `--lanes`, and `./test_alpine.sh --suite` |
| `image.yml` | A push to master or a `v*` tag that changes what's in the image, or by hand | The Dockerfile's `build` stage, for x86-64 and ARM64, tried with `./test_alpine.sh`. From master or a tag, it's then pushed as `ghcr.io/sloppy-lang/sloppy` |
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
tests/mutate.sh --timeout 900 mutants.tsv -- bash -c 'cd compiler && mkdir -p build && odin build src -out:build/sloppy -debug && kit/build.sh && tests/processes/test.sh'
```

Many steps keep their list as `tests/NAME/mutants.tsv`. Don't run several at once, as each compiles and tests a lot. Anything that can change the desktop needs its `PATH` cut down to fakes, as `examples/gallery/test.sh` does.
