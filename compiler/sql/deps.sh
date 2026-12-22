#!/usr/bin/env bash
# Builds libpg_query, PostgreSQL's own parser as a library (BSD-3). Pinned to the PG 17 line, like pg17_catalog.txt.
#
#   sql/deps.sh         it and SQLite, for the compiler on this machine
#   sql/deps.sh wasm    the same two for the compiler as WebAssembly, with wasi-sdk, which is fetched into build/ the first time
#   sql/deps.sh amalgamation    SQLite's source in build/, and where that is
#   sql/deps.sh cross TRIPLE    the same two for the compiler on another machine, with `zig cc -target TRIPLE`, into build/cross/TRIPLE: see release.sh
set -euo pipefail
cd "$(dirname "$0")"
TAG=17-6.2.5
TAG_URL=https://codeload.github.com/pganalyze/libpg_query/tar.gz/refs/tags/$TAG
TAG_SHA3=2a3c1f1e14c6eaded90f034ae7f32253e2a5e3f80b451acce03521041694d1cc
SQLITE=3540100
SQLITE_BUILD=3 # for when the flags below change
SQLITE_URL=https://www.sqlite.org/2026/sqlite-amalgamation-$SQLITE.zip
SQLITE_SHA3=92281c86e2957f9b9305890f9ac04204caa7b677cc868dc326d942689df28e30
# DQS=0 refuses `"text"` as a string, which SQLite otherwise accepts when no column has that name. THREADSAFE=2 lets each thread have connections of its
# own, as the analyzer's tests do: with 0, opening one raced SQLite's start-up and failed a run in three.
SQLITE_FLAGS=(-DSQLITE_THREADSAFE=2 -DSQLITE_DQS=0 -DSQLITE_OMIT_LOAD_EXTENSION -DSQLITE_OMIT_DEPRECATED -DSQLITE_DEFAULT_FOREIGN_KEYS=1
  -DSQLITE_ENABLE_MATH_FUNCTIONS -DSQLITE_ENABLE_FTS5 -DSQLITE_ENABLE_RTREE)
WASI_SDK=34.0
WASM_BUILD=1 # for when the flags or the headers in wasm/ change

mkdir -p ../build
work="$(mktemp -d "$PWD/../build/deps.XXXXXX")"
trap 'rm -rf "$work"' EXIT

fetch() { # a URL, where it goes, and the SHA-3 it has to have
  curl -fsSL -o "$2" "$1"
  # macOS's openssl may not know SHA-3, and its python3 does.
  got="$(openssl dgst -sha3-256 "$2" 2>/dev/null | sed 's/.*= //')"
  if ! [[ "$got" =~ ^[0-9a-f]{64}$ ]]; then
    got="$(python3 -c 'import hashlib, sys; print(hashlib.sha3_256(open(sys.argv[1], "rb").read()).hexdigest())' "$2")"
  fi
  if [ "$got" != "$3" ]; then
    echo "$1 isn't what was pinned: $got" >&2
    exit 1
  fi
}

# wasi-sdk is clang with WASI's libc, and a wasm-ld. It stays in build/, as build_wasm.sh links with it too.
wasi_sdk() {
  sdk="$PWD/../build/wasi-sdk"
  if [ -x "$sdk/bin/clang" ] && [ "$(head -n1 "$sdk/VERSION" 2>/dev/null)" = "$WASI_SDK" ]; then return; fi
  local for_this sha3
  case "$(uname -s)-$(uname -m)" in
  Linux-x86_64) for_this=x86_64-linux sha3=f005675cd968d099f460560f99c240a78135895aa1f7e09c2198439e795752ae ;;
  Linux-aarch64) for_this=arm64-linux sha3=93c3e7b3663c4569d3d32b54bf8744c1fa556c50a11197ebe30e5cf8b67084a7 ;;
  Darwin-arm64) for_this=arm64-macos sha3=c94ef6edc930f717a166891cb383a8d0a53e1352d36c61e863fff5b33ee7b963 ;;
  Darwin-x86_64) for_this=x86_64-macos sha3=f7e3bcce7f29c71ca2b061ba5dd5580f54d578560eace1cad6ece13405378b3f ;;
  *)
    echo "there's no wasi-sdk $WASI_SDK pinned here for $(uname -s) on $(uname -m)" >&2
    exit 1
    ;;
  esac
  fetch "https://github.com/WebAssembly/wasi-sdk/releases/download/wasi-sdk-${WASI_SDK%%.*}/wasi-sdk-$WASI_SDK-$for_this.tar.gz" "$work/wasi-sdk.tar.gz" "$sha3"
  mkdir "$work/wasi-sdk"
  tar -xzf "$work/wasi-sdk.tar.gz" -C "$work/wasi-sdk" --strip-components=1
  rm -rf "$sdk"
  mv "$work/wasi-sdk" "$sdk"
  echo "fetched wasi-sdk $WASI_SDK"
}

# Each library as one object, lib/wasm/sqlite3.o and lib/wasm/pg_query.o. For WASM, Odin links a `foreign import` that's a .o and takes any other for the
# name of a module to import from, so those are what sqlite.odin and parse.odin name. The libc they call isn't in them: build_wasm.sh links wasi-sdk's.
# Folding that in as well made an object wasm-ld 23 couldn't read back.
wasm_deps() {
  local tag="$WASI_SDK $TAG $SQLITE-$SQLITE_BUILD $WASM_BUILD"
  wasi_sdk
  if [ -f lib/wasm/sqlite3.o ] && [ -f lib/wasm/pg_query.o ] && [ "$(cat lib/wasm/.tag 2>/dev/null)" = "$tag" ]; then return; fi
  local cc=("$sdk/bin/clang" --target=wasm32-wasip1 -O2 -g0 -w)
  fetch "$SQLITE_URL" "$work/sqlite.zip" "$SQLITE_SHA3"
  unzip -q -d "$work" "$work/sqlite.zip"
  # Nothing there shares a file between processes, so there's no write-ahead log, which wants shared memory.
  "${cc[@]}" -c "$work/sqlite-amalgamation-$SQLITE/sqlite3.c" -o "$work/sqlite3.o" "${SQLITE_FLAGS[@]}" -DSQLITE_OMIT_WAL
  fetch "$TAG_URL" "$work/libpg_query.tar.gz" "$TAG_SHA3"
  mkdir "$work/libpg_query" "$work/pg"
  tar -xzf "$work/libpg_query.tar.gz" -C "$work/libpg_query" --strip-components=1
  # Its Makefile's sources and flags, without -fPIC. PostgreSQL leaves a parse that fails with longjmp, which WASM has through exception handling: the older
  # proposal's here, which Node and browsers run. What WASI hasn't got, its libc stands in for when asked (the _WASI_EMULATED ones), or wasm/ does.
  local pg="$work/libpg_query" source
  for source in "$pg"/src/*.c "$pg"/src/postgres/*.c "$pg/vendor/protobuf-c/protobuf-c.c" "$pg/vendor/xxhash/xxhash.c" "$pg/protobuf/pg_query.pb-c.c"; do
    printf '%s\0' "$source"
  done | xargs -0 -P "$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)" -I{} sh -c 'out=$1; shift; "$@" -c "$0" -o "$out/$(basename "$0" .c).o"' {} "$work/pg" \
    "${cc[@]}" -I"$pg" -I"$pg/vendor" -I"$pg/src/include" -I"$pg/src/postgres/include" -I"$PWD/wasm" -include "$PWD/wasm/sigsetjmp.h" \
    -fno-strict-aliasing -fwrapv -mllvm -wasm-enable-sjlj -DEHOSTDOWN=117 \
    -D_WASI_EMULATED_SIGNAL -D_WASI_EMULATED_GETPID -D_WASI_EMULATED_PROCESS_CLOCKS -D_WASI_EMULATED_MMAN
  "$sdk/bin/wasm-ld" -r -o "$work/pg_query.o" "$work"/pg/*.o
  mkdir -p lib/wasm
  mv "$work/sqlite3.o" "$work/pg_query.o" lib/wasm/
  echo "$tag" > lib/wasm/.tag
  echo "built SQLite $SQLITE and libpg_query $TAG for WebAssembly"
}
if [ "${1:-}" = wasm ]; then
  wasm_deps
  exit 0
fi

# SQLite's source, kept in build/, for what compiles it into a program for WebAssembly with flags of its own: the site's toolchain.sh, and SLOPPY_WASM_SQLITE
# can name its sqlite3.c.
if [ "${1:-}" = amalgamation ]; then
  if [ ! -f "../build/sqlite-amalgamation-$SQLITE/sqlite3.c" ]; then
    fetch "$SQLITE_URL" "$work/sqlite.zip" "$SQLITE_SHA3"
    unzip -q -d "$work" "$work/sqlite.zip"
    # Another run can have put it there meanwhile.
    mv "$work/sqlite-amalgamation-$SQLITE" ../build/ 2>/dev/null || [ -f "../build/sqlite-amalgamation-$SQLITE/sqlite3.c" ]
  fi
  echo "$PWD/../build/sqlite-amalgamation-$SQLITE"
  exit 0
fi

# Both for a compiler that runs somewhere else. libpg_query has no debugging information here, since this one archive is also what that compiler carries
# for a program that imports `pgparse`.
if [ "${1:-}" = cross ]; then
  triple=${2:?"sql/deps.sh cross TRIPLE, as zig names one: aarch64-macos.11.0"}
  zig=${ZIG:-zig}
  out="$PWD/../build/cross/$triple"
  tag="$TAG $SQLITE-$SQLITE_BUILD $($zig version)"
  if [ -f "$out/libsqlite3.a" ] && [ -f "$out/libpg_query.a" ] && [ "$(cat "$out/.tag" 2>/dev/null)" = "$tag" ]; then exit 0; fi
  mkdir -p "$out"
  fetch "$SQLITE_URL" "$work/sqlite.zip" "$SQLITE_SHA3"
  unzip -q -d "$work" "$work/sqlite.zip"
  $zig cc -target "$triple" -O2 -w -c "$work/sqlite-amalgamation-$SQLITE/sqlite3.c" -o "$work/sqlite3.o" "${SQLITE_FLAGS[@]}"
  rm -f "$out/libsqlite3.a"
  $zig ar rcs "$out/libsqlite3.a" "$work/sqlite3.o"
  fetch "$TAG_URL" "$work/libpg_query.tar.gz" "$TAG_SHA3"
  mkdir "$work/libpg_query"
  tar -xzf "$work/libpg_query.tar.gz" -C "$work/libpg_query" --strip-components=1
  make -s -C "$work/libpg_query" -j"$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)" build CC="$zig cc -target $triple -w" AR="$zig ar" CFLAGS_OPT_LEVEL="-O3 -g0" >/dev/null 2>&1
  cp "$work/libpg_query/libpg_query.a" "$out/libpg_query.a"
  echo "$tag" > "$out/.tag"
  echo "built SQLite $SQLITE and libpg_query $TAG for $triple"
  exit 0
fi

# SQLite itself, so the compiler checks queries with the real engine. Only the compiler links this one.
if [ ! -f lib/libsqlite3.a ] || [ "$(cat lib/.sqlite-tag 2>/dev/null)" != "$SQLITE-$SQLITE_BUILD" ]; then
  fetch "$SQLITE_URL" "$work/sqlite.zip" "$SQLITE_SHA3"
  unzip -q -d "$work" "$work/sqlite.zip"
  "${CC:-cc}" -O2 -c "$work/sqlite-amalgamation-$SQLITE/sqlite3.c" -o "$work/sqlite3.o" "${SQLITE_FLAGS[@]}"
  mkdir -p lib
  rm -f lib/libsqlite3.a
  ar rcs lib/libsqlite3.a "$work/sqlite3.o"
  echo "$SQLITE-$SQLITE_BUILD" > lib/.sqlite-tag
  echo "built SQLite $SQLITE"
fi

# What a program that imports `pgparse` links, which the compiler carries: the same, without its debugging information.
runtime_copy() {
  if [ ! -f lib/libpg_query_runtime.a ] || [ lib/libpg_query.a -nt lib/libpg_query_runtime.a ]; then
    "${STRIP:-strip}" -S -o lib/libpg_query_runtime.a lib/libpg_query.a
  fi
}
if [ -f lib/libpg_query.a ] && [ "$(cat lib/.tag 2>/dev/null)" = "$TAG" ]; then
  runtime_copy
  exit 0
fi
fetch "$TAG_URL" "$work/libpg_query.tar.gz" "$TAG_SHA3"
mkdir "$work/libpg_query"
tar -xzf "$work/libpg_query.tar.gz" -C "$work/libpg_query" --strip-components=1
make -s -C "$work/libpg_query" -j"$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)" build >/dev/null
mkdir -p lib
cp "$work/libpg_query/libpg_query.a" lib/libpg_query.a
echo "$TAG" > lib/.tag
runtime_copy
echo "built libpg_query $TAG"
