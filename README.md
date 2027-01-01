# Sloppy

Yet another slop-lang, but with SQL?

From intrusive thoughts and excessive prompting. Worked on my machine, maybe it will on yours.

```slop
import std/sql { Db, DbError }

schema sqlite {
  create table books (
    id integer primary key,
    title text not null,
    year integer
  );
}

fn dated(db: Db, after: int) {
  return db.sql {
    select title, year from books
    where year is not null and year > ${after}
    order by year
  }
}

fn main(): Result<void, DbError> {
  let db = try Db.open(":memory:")
  try db.migrate()

  try db.sql {
    insert into books (title, year)
    values ('Emma', 1815), ('Dune', 1965), ('Beowulf', null)
  }

  for row in try dated(db, 1900) {
    print("${row.title}, ${row.year + 1}")
  }
  return Ok()
}
```

The row's type comes from the schema and the query. `year` can be null, but the `where` rules that out, so `row.year + 1` compiles. Take the `where` out and it doesn't.

## Install

There are no prebuilt binaries yet. Building from source needs Linux, on x86-64 or ARM64, [Odin](https://odin-lang.org) `dev-2026-10` or newer, `clang` and LLVM 20 or newer, the development packages of SQLite, libpq and OpenSSL, a few common tools, and the network the first time:

```sh
git clone https://github.com/sloppy-lang/sloppy
cd sloppy
./install.sh
```

That puts `sloppy` in `~/.local/bin`. [The install page](site/src/content/docs/install.mdx) has the rest: what each part of the library needs, upgrading and uninstalling.

## Docs

- [The docs site](https://sloppy.datasnok.cool), whose pages are in [`site/src/content/docs`](site/src/content/docs/). [The tour](https://sloppy.datasnok.cool/docs/tour/) is the place to start.
- `sloppy reference` prints the language on one page, and `sloppy doc` lists what's there to use. Both work offline.

## What's where

- `compiler/`: the compiler, in Odin. `compiler/rt` is the runtime, also in Odin, `compiler/lib` the standard library, and `compiler/kit` what writes machine code.
- `site/`: the docs site and the playground.
- `examples/`: small programs written in Sloppy, from a window to a chat server. See [`examples/README.md`](examples/README.md).
- `editors/vscode`: a VS Code extension.
- `benchmarks/`: programs that measure what parts of Sloppy cost. See [`benchmarks/README.md`](benchmarks/README.md).

Other repositories: sloppy-dev (design and plans), sloppy-kit, sloppy-editor, dbui and desktop-apps.

## Contributing

[`CONTRIBUTING.md`](CONTRIBUTING.md) says how to build the compiler, run its tests, and where to start reading.

## State

Sloppy is young and changes often, sometimes in ways that break code. It builds programs on Linux. On a Mac the compiler can check them, and building there isn't supported. There's no stable release yet.

The licence isn't chosen yet. TODO(owner): the licence.
