#!/usr/bin/env bash
# Builds the compiler for other machines from this one, into build/release: a .tar.gz holding `sloppy` for each, and SHA256SUMS.
#
#   ./release.sh                                   Linux and macOS, x86-64 and ARM64
#   ./release.sh aarch64-macos.11.0                only what's named, as zig names a target
#   ./release.sh x86_64-linux-musl                 for Alpine: linked statically, and what it carries for `import std/pgparse` is musl's too
#   KIT_LLVM=DIR ./release.sh x86_64-linux-gnu.2.28
#                                                  with the kit too, as kit/ beside `sloppy`, where the compiler finds it
#   KIT=DIR ./release.sh x86_64-linux-gnu.2.28     with the kit in DIR, built from this checkout by `KIT_LLVM=... KIT_PG_QUERY=... kit/build.sh
#                                                  --no-sanitizers --target x86_64-linux-musl` on another machine, as CI builds it on an older
#                                                  glibc, with build/cross/TRIPLE/libpg_query.a from there too
#
# It needs Odin and zig, with ZIG="zig 0.15.2" to say which. Odin compiles the compiler to an object for the target, since it links only for the machine
# it's on, and `zig cc` compiles SQLite and libpg_query and links. A Linux one runs on glibc 2.28 or newer, and a macOS one on 11 or newer.
#
# Only one that this machine can run is tried here. What's built still needs clang where it runs: with no kit beside it, a build goes through C.
#
# Without KIT_LLVM there's no kit in what's built, so the default strict build, `--backend native` and `--backend llvm`, needs one built where
# the compiler runs (kit/build.sh, which install.sh runs); without it, builds take the C path and say so. With KIT_LLVM naming an LLVM 22 with
# its static libraries, as LLVM's own release for Linux x86-64 is, the archive for Linux x86-64 with glibc carries a kit that kit/build.sh builds
# into build/cross/TRIPLE/kit: LLVM and lld linked into it, its own ld.lld, and a link recipe that finds the C library's and GCC's startup files
# where it links. Building one needs this machine to be Linux x86-64, with clang, python3 and the libraries' development files kit/build.sh asks
# for. The kit needs a glibc as new as the one it was built with, and so does a program it builds, so build it on the oldest glibc that's to be
# supported, which it names in kit/glibc, for the compiler to say so on an older one. It has no sanitizers' runtimes, which are most of a kit's
# size: `--sanitize` and `--tsan` say they're missing and how to get them. It holds the runtime for `--target x86_64-linux-musl`
# too, which zig's C library is built into once (KIT_ZIG names that zig, or it's ZIG's). Only that archive has a kit.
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
  carried=(sloppy)
  if [ -n "${KIT:-}" ] && [ "$os-$arch-$abi" = linux-x86_64-gnu ]; then
    [ -e "$KIT/llvm.so" ] && [ -e "$KIT/ld.lld" ] && [ -e "$KIT/runtime/runtime.id" ] ||
      { echo "release.sh: KIT names $KIT, which isn't a kit that can be carried: it needs llvm.so, ld.lld and runtime/ (KIT_LLVM=... kit/build.sh)" >&2; exit 1; }
    # The compiler checks the kit's libpg_query against the one it holds.
    cmp -s "$KIT/runtime/libpg_query_runtime.a" "$deps/libpg_query.a" ||
      { echo "release.sh: KIT's libpg_query isn't $deps/libpg_query.a, which this compiler holds: build the kit with KIT_PG_QUERY naming that" >&2; exit 1; }
    rm -rf "$deps/kit"
    cp -R "$KIT" "$deps/kit"
    carried+=(kit)
  elif [ -n "${KIT_LLVM:-}" ]; then
    if [ "$os-$arch-$abi" = linux-x86_64-gnu ] && [ "$(uname -s)-$(uname -m)" = Linux-x86_64 ]; then
      # Without the sanitizers' runtimes, which are most of a kit's size: `--sanitize` and `--tsan` say they're missing and how to get them.
      # With x86-64 musl's, for a static program built with nothing else (4 MB more packed); AArch64's wait until they've been run there.
      kit_zig=${KIT_ZIG:-$($ZIG env | sed -n 's/^ *\.zig_exe = "\(.*\)",$/\1/p')}
      # With the libpg_query this compiler holds, which it checks the kit's against.
      KIT_OUT=$deps/kit KIT_ZIG=$kit_zig KIT_PG_QUERY=$deps/libpg_query.a kit/build.sh --no-sanitizers --target x86_64-linux-musl
      carried+=(kit)
    else
      echo "release.sh: $name has no kit: there's a kit for Linux x86-64 with glibc only, built on such a machine"
    fi
  fi
  # What kit/build.sh keeps to know what's up to date stays here.
  tar -czf "$out/$name.tar.gz" --exclude='*.inputs' -C "$deps" "${carried[@]}"
  (cd "$out" && { sha256sum "$name.tar.gz" 2>/dev/null || shasum -a 256 "$name.tar.gz"; } >> SHA256SUMS)
  echo "$out/$name.tar.gz"
done
