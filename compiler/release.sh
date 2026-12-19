#!/usr/bin/env bash
# Builds the compiler for other machines from this one, into build/release: a .tar.gz holding `sloppy` for each, and SHA256SUMS.
#
#   ./release.sh                                   Linux and macOS, x86-64 and ARM64
#   ./release.sh aarch64-macos.11.0                only what's named, as zig names a target
#   ./release.sh x86_64-linux-musl                 for Alpine: linked statically, and what it carries for `import std/pgparse` is musl's too
#
# It needs Odin and zig, with ZIG="zig 0.15.2" to say which. Odin compiles the compiler to an object for the target, since it links only for the machine
# it's on, and `zig cc` compiles SQLite and libpg_query and links. A Linux one runs on glibc 2.28 or newer, and a macOS one on 11 or newer.
#
# Only one that this machine can run is tried here. What's built still needs clang where it runs, as any `sloppy` does.
#
# There's no kit in what's built, so `--backend native` and `--backend llvm` need one built where the compiler runs (kit/build.sh, which
# install.sh runs). A kit can't be copied to another machine yet: its link command names that machine's linker, crt files and libgcc, and
# llvm.so links that machine's libLLVM.
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")"

if [ -z "${ZIG:-}" ]; then
  # As `--target` looks for it: plain zig, or one that's told its version each time.
  if zig version >/dev/null 2>&1; then ZIG=zig
  elif zig 0.15.2 version >/dev/null 2>&1; then ZIG="zig 0.15.2"
  else
    echo "release.sh: there's no working \`zig\` on the PATH. ZIG=\"zig 0.15.2\" says which to use." >&2
    exit 1
  fi
fi
export ZIG

[ $# -gt 0 ] || set -- x86_64-linux-gnu.2.28 aarch64-linux-gnu.2.28 aarch64-macos.11.0 x86_64-macos.11.0

commit=g$(git rev-parse --short HEAD)
git diff --quiet HEAD || commit+=-dirty

out=$PWD/build/release
mkdir -p "$out"
rm -f "$out/SHA256SUMS"
for triple in "$@"; do
  IFS=- read -r arch os abi <<<"$triple"
  os=${os%%.*} abi=${abi%%.*}
  case "$arch" in
  x86_64) odin_arch=amd64 ;;
  aarch64) odin_arch=arm64 ;;
  *) odin_arch= ;;
  esac
  case "$os" in
  linux) odin_os=linux libs=(-lm -lpthread -ldl) ;;
  macos) odin_os=darwin libs=() ;;
  *) odin_os= ;;
  esac
  if [ -z "$odin_arch" ] || [ -z "$odin_os" ]; then
    echo "release.sh: $triple isn't x86_64 or aarch64 for linux or macos, which is what the compiler runs on" >&2
    exit 1
  fi
  name=sloppy-$os-$arch
  [ "$abi" != musl ] || name+=-musl

  sql/deps.sh cross "$triple"
  deps=$PWD/build/cross/$triple
  rm -rf "$deps/odin"
  mkdir "$deps/odin"
  # Source locations are only file names, and `-s` leaves out debugging information, so nothing says where this machine keeps its checkout.
  odin build src -build-mode:obj "-target:${odin_os}_$odin_arch" -o:speed -source-code-locations:filename "-out:$deps/odin/sloppy.o" \
    "-define:SLOPPY_COMMIT=$commit" "-define:SLOPPY_PG_QUERY_A=$deps/libpg_query.a"
  $ZIG cc -target "$triple" -s -o "$deps/sloppy" "$deps"/odin/*.o "$deps/libsqlite3.a" "$deps/libpg_query.a" "${libs[@]}"

  # The same machine can still lack the libc it was linked for, so one that doesn't start isn't an error.
  host=$(uname -s)-$(uname -m)
  if [ "${host/Darwin-arm64/macos-aarch64}" = "macos-$arch" ] || [ "$host" = "Linux-$arch" ] && [ "$os" = linux ]; then
    "$deps/sloppy" version || echo "$name didn't run here"
  fi
  tar -czf "$out/$name.tar.gz" -C "$deps" sloppy
  (cd "$out" && { sha256sum "$name.tar.gz" 2>/dev/null || shasum -a 256 "$name.tar.gz"; } >> SHA256SUMS)
  echo "$out/$name.tar.gz"
done
