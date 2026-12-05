# Writing Sloppy

Run `sloppy reference` first: it's the language on one page, including what's different from what you'd assume. `sloppy doc` lists what's there to use, and `sloppy doc NAME` shows one package or thing, with its signature and comment. Both work offline and need no files, because the compiler holds them. `sloppy doc --machine` gives the same, one result per line.

`sloppy check FILE` is the fastest way to find out if something's right. Its errors usually say exactly what to write, so read the `help` line before guessing again. Once it checks, `sloppy lint FILE` reports what's unused, what can't run, and what's most likely not meant.

For work on the compiler itself, `CONTRIBUTING.md` says how to build and test it, and `compiler/docs/internals.md` how it works. What the language and its libraries do is in `site/src/content/docs`. `DESIGN.md` in sloppy-dev, at `../sloppy-dev`, says why. A ` ```slop ` sample in `compiler/docs` or `CONTRIBUTING.md` is compiled by the tests, and a ` ```ts ` one is a sketch.

There, `sloppy` on your PATH is whatever `install.sh` last installed, without your changes. Use `compiler/build/sloppy`, built from your checkout with `odin build src -out:build/sloppy -debug` in `compiler/`.
