#!/usr/bin/env bash
# Builds the compiler for other machines from this one, into build/release: a .tar.xz holding `sloppy` for each, and SHA256SUMS.
#
#   ./release.sh                                   Linux and macOS, x86-64 and ARM64
#   ./release.sh aarch64-macos.11.0                only what's named, as zig names a target
#   ./release.sh x86_64-linux-musl                 for Alpine, with its kit: the Dockerfile's `archive` stage, so it takes Docker, on a machine
#                                                  of that architecture
#   KIT_LLVM=DIR ./release.sh x86_64-linux-gnu.2.28
#                                                  with the kit too, as kit/ beside `sloppy`, where the compiler finds it
#   KIT="DIR ..." ./release.sh TRIPLE...           with the kit in DIR for each Linux glibc triple of its architecture, built from this checkout by
#                                                  `KIT_LLVM=... KIT_LIBS=1 KIT_GOOEY=1 KIT_PG_QUERY=... kit/build.sh --no-sanitizers
#                                                  --target ARCH-linux-musl --target ARCH-linux-gnu` on another machine, as CI builds it on an
#                                                  older glibc, for x86-64 and for ARM64, with
#                                                  build/cross/TRIPLE/libpg_query.a from there too
#
# It needs Odin and zig, with ZIG="zig 0.15.2" to say which. Odin compiles the compiler to an object for the target, since it links only for the machine
# it's on, and `zig cc` compiles SQLite and libpg_query and links. A Linux one runs on glibc 2.28 or newer, and a macOS one on 11 or newer.
#
# Only one that this machine can run is tried here.
#
# There's no kit for a Mac, so building programs there isn't supported: the macOS ones check, format and answer an editor, and say so when asked for
# a build.
#
# Without KIT or KIT_LLVM there's no kit in what's built, and the compiler can't build a program until there's one, from kit/build.sh in the same
# checkout where it runs. With KIT_LLVM naming an LLVM 22 with its static libraries, as LLVM's own releases for Linux are, the archive for Linux with
# glibc on this machine's architecture carries a kit that kit/build.sh builds
# into build/cross/TRIPLE/kit: LLVM and lld linked into it, its own ld.lld, and a link recipe that finds the C library's and GCC's startup files
# where it links. Building one needs this machine to be Linux, with clang, python3 and the libraries' development files kit/build.sh asks
# for, and what kit/libs.sh and kit/gooey.sh say they need. The kit needs a glibc as new as the one it was built with, and so does a program it
# builds, so build it on the oldest glibc that's to be supported, which it names in kit/glibc, for the compiler to say so on an older one. It has no
# sanitizers' runtimes, which are most of a kit's size: `--sanitize` and `--tsan` say they're missing and how to get them. It holds a clang for a
# package's own C, and the runtime for `--target ARCH-linux-musl` of its architecture, with zig's C library (KIT_ZIG names that zig, or it's ZIG's)
# and what kit/libs.sh builds, OpenSSL, SQLite, libpq and libpg_query. So it needs nothing of the machine it's on to build a static program with any
# of those, and on one with no C library to link with, that's what a build makes. And it holds the runtime for `--target ARCH-linux-gnu`, with the
# same libraries and what kit/gooey.sh builds, SDL and its fonts, for a desktop app, which can't be static.
#
# Alpine's compiler is linked with musl's shared libc, since a static program can't load the kit's writers. Its kit uses Alpine's own LLVM, llvm20-libs,
# and its linker and startup files, gcc's and musl-dev's, which are the packages to add where it runs.
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")"

if [ -z "${ZIG:-}" ]; then
  # Plain zig, or one that's told its version each time.
  if zig version >/dev/null 2>&1; then ZIG=zig
  elif zig 0.15.2 version >/dev/null 2>&1; then ZIG="zig 0.15.2"
  else
    echo "release.sh: there's no working \`zig\` on the PATH. ZIG=\"zig 0.15.2\" says which to use." >&2
    exit 1
  fi
fi
export ZIG

[ $# -gt 0 ] || set -- x86_64-linux-gnu.2.28 aarch64-linux-gnu.2.28 aarch64-macos.11.0 x86_64-macos.11.0

# COMMIT says it where there's no git, as in the Dockerfile, and can be empty.
if [ -n "${COMMIT+said}" ]; then commit=$COMMIT
else
  commit=g$(git rev-parse --short HEAD)
  git diff --quiet HEAD || commit+=-dirty
fi

add() { # an archive in $out, to its sums
  (cd "$out" && { sha256sum "$1.tar.xz" 2>/dev/null || shasum -a 256 "$1.tar.xz"; } >> SHA256SUMS)
  echo "$out/$1.tar.xz"
}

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
  if [ "$abi" = musl ]; then
    name+=-musl
    [ "$(uname -s)-$(uname -m)" = "Linux-$arch" ] || { echo "release.sh: $triple is built by the Dockerfile, on Linux on $arch" >&2; exit 1; }
    docker build --quiet --target archive --build-arg "COMMIT=$commit" --output "$out" ..
    add "$name"
    continue
  fi

  sql/deps.sh cross "$triple"
  deps=$PWD/build/cross/$triple
  rm -rf "$deps/odin"
  mkdir "$deps/odin"
  # Source locations are only file names, and `-s` leaves out debugging information, so nothing says where this machine keeps its checkout.
  odin build src -build-mode:obj "-target:${odin_os}_$odin_arch" -o:speed -source-code-locations:filename "-out:$deps/odin/sloppy.o" \
    ${commit:+"-define:SLOPPY_COMMIT=$commit"} "-define:SLOPPY_PG_QUERY_A=$deps/libpg_query.a"
  $ZIG cc -target "$triple" -s -o "$deps/sloppy" "$deps"/odin/*.o "$deps/libsqlite3.a" "$deps/libpg_query.a" "${libs[@]}"

  # The same machine can still lack the libc it was linked for, so one that doesn't start isn't an error.
  host=$(uname -s)-$(uname -m)
  if [ "${host/Darwin-arm64/macos-aarch64}" = "macos-$arch" ] || [ "$host" = "Linux-$arch" ] && [ "$os" = linux ]; then
    "$deps/sloppy" version || echo "$name didn't run here"
  fi
  carried=(sloppy)
  kit=
  if [ "$os-$abi" = linux-gnu ]; then
    # The one its runtime's stamp says is for this architecture (lab_runtime_prefix in the compiler).
    for dir in ${KIT:-}; do
      [ -e "$dir/llvm.so" ] && [ -e "$dir/ld.lld" ] && [ -e "$dir/runtime/runtime.id" ] ||
        { echo "release.sh: KIT names $dir, which isn't a kit that can be carried: it needs llvm.so, ld.lld and runtime/ (KIT_LLVM=... kit/build.sh)" >&2; exit 1; }
      [[ $(<"$dir/runtime/runtime.id") != "linux-$odin_arch-v"* ]] || kit=$dir
    done
  fi
  if [ -n "$kit" ]; then
    # The compiler checks the kit's libpg_query against the one it holds.
    cmp -s "$kit/runtime/libpg_query_runtime.a" "$deps/libpg_query.a" ||
      { echo "release.sh: KIT's libpg_query isn't $deps/libpg_query.a, which this compiler holds: build the kit with KIT_PG_QUERY naming that" >&2; exit 1; }
    rm -rf "$deps/kit"
    cp -R "$kit" "$deps/kit"
    carried+=(kit)
  elif [ -n "${KIT_LLVM:-}" ]; then
    if [ "$os-$abi" = linux-gnu ] && [ "$(uname -s)-$(uname -m)" = "Linux-$arch" ]; then
      # Without the sanitizers' runtimes, which are most of a kit's size: `--sanitize` and `--tsan` say they're missing and how to get them.
      # With the same architecture's musl and glibc and their static libraries, for a static program and a desktop app built with nothing else.
      kit_zig=${KIT_ZIG:-$($ZIG env | sed -n 's/^ *\.zig_exe = "\(.*\)",$/\1/p')}
      # With the libpg_query this compiler holds, which it checks the kit's against, and std's C as this compiler prepares it.
      KIT_OUT=$deps/kit KIT_LIBS=1 KIT_GOOEY=1 KIT_ZIG=$kit_zig KIT_PG_QUERY=$deps/libpg_query.a SLOPPY=$deps/sloppy \
        kit/build.sh --no-sanitizers --target "$arch-linux-musl" --target "$arch-linux-gnu"
      carried+=(kit)
    else
      echo "release.sh: $name has no kit: one for Linux is built on a machine of its architecture, and named by KIT elsewhere, and there's none for macOS"
    fi
  fi
  # What kit/build.sh keeps to know what's up to date stays here. Sorted by the files' own names, which puts the targets' copies of a library side by side:
  # they're much the same, and further apart than the 64 MB `xz -9` looks back over, the most Alpine's tar unpacks. It makes the archive an eighth smaller.
  (cd "$deps" && find "${carried[@]}" ! -type d ! -name '*.inputs') | awk -F/ '{ print $NF "\t" $0 }' | LC_ALL=C sort | cut -f2- |
    tar -cf - -C "$deps" -T - | xz -T0 -9 >"$out/$name.tar.xz"
  add "$name"
done
