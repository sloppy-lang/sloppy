#!/usr/bin/env bash
# Builds the compiler from this checkout, and the kit it builds programs with, and installs both. What's installed is only replaced once the new
# ones have been built and the compiler runs.
#
#   ./install.sh                         the compiler into ~/.local/bin, and its kit into ~/.local/lib/sloppy/kit
#   SLOPPY_BIN=/some/dir ./install.sh    the compiler into there, and its kit into ../lib/sloppy/kit from there
#   KIT_LLVM=/some/llvm ./install.sh     with a kit that carries its own LLVM and linker, from an LLVM 22 with its static libraries
#                                        (compiler/kit/build.sh says more)
#
# It needs Odin (ODIN says which) and clang 20 or newer. The LLVM writer also needs clang++ and llvm-config of the same version. The kit uses python3 and pkg-config with the
# development files of SQLite, libpq and OpenSSL. The kit is for Linux, on x86-64 and ARM64. On a Mac there's none yet, so what's installed there checks programs and can't build them.
set -euo pipefail

bin=${SLOPPY_BIN:-$HOME/.local/bin}
cd "$(dirname "$(readlink -f "$0")")/compiler"

ODIN_AT_LEAST=2026-10 # as CONTRIBUTING.md says
odin=${ODIN:-odin}
if ! command -v "$odin" >/dev/null; then
  echo "install.sh: it takes Odin dev-$ODIN_AT_LEAST or newer to build the compiler: https://odin-lang.org" >&2
  exit 1
fi
# `odin version` says `odin version dev-2026-10:84bc3fc21`. One that says something else is let through, and the build says what's wrong.
odin_is=$("$odin" version 2>/dev/null | sed -n 's/.*dev-\([0-9][0-9][0-9][0-9]-[0-9][0-9]\).*/\1/p')
if [ -n "$odin_is" ] && [[ "$odin_is" < "$ODIN_AT_LEAST" ]]; then
  echo "install.sh: this Odin is dev-$odin_is, and the compiler needs dev-$ODIN_AT_LEAST or newer: https://odin-lang.org" >&2
  exit 1
fi
if ! command -v clang >/dev/null; then
  echo "install.sh: there's no clang, which Odin links the compiler with, and which compiles the kit's runtime. Install clang." >&2
  exit 1
fi
# It compares what it built with what's pinned, and only builds again what's changed.
sql/deps.sh

# A ZIP or tarball of the source has no git, and then `sloppy version` names no commit.
defines=()
if commit=g$(git rev-parse --short HEAD 2>/dev/null); then
  git diff --quiet HEAD 2>/dev/null || commit+=-dirty
  defines+=("-define:SLOPPY_COMMIT=$commit")
fi

mkdir -p build "$bin"
# Without the paths of this checkout in it: source locations are only file names, and libpg_query's debugging information is left out.
"$odin" build src -out:build/sloppy-install -o:speed -source-code-locations:filename -extra-linker-flags:-Wl,-S ${defines[@]+"${defines[@]}"}
build/sloppy-install version >/dev/null

builds=true
case "$(uname -s)-$(uname -m)" in
Linux-x86_64 | Linux-aarch64)
  if ! SLOPPY=build/sloppy-install kit/build.sh; then
    echo "install.sh: the kit didn't build, as above, and a build needs it, so nothing was installed" >&2
    exit 1
  fi
  ;;
*) builds=false ;;
esac

# The kit goes where the compiler looks for it: ../lib/sloppy/kit from where the compiler is. One from an install before would be refused as out of date.
kit=$(dirname "$bin")/lib/sloppy/kit
rm -rf "$kit.new.$$" "$kit.old.$$"
if $builds; then
  mkdir -p "$kit.new.$$"
  cp -R build/kit/. "$kit.new.$$"
fi
# A rename, so a program that's using the old one goes on using it, and nothing ever sees half a file.
cp build/sloppy-install "$bin/.sloppy.$$"
mv -f "$bin/.sloppy.$$" "$bin/sloppy"
[ ! -e "$kit" ] || mv "$kit" "$kit.old.$$"
! $builds || mv "$kit.new.$$" "$kit"
rm -rf "$kit.old.$$"

"$bin/sloppy" version
if ! $builds; then
  echo "Building and running programs isn't supported on this machine: Sloppy builds on Linux only, on x86-64 and ARM64. Here \`sloppy check\`, \`lint\`, \`fmt\` and an editor work."
elif [ ! -e "$kit/llvm.so" ]; then
  echo "There's no llvm-config here, so the kit has no LLVM writer. Use \`--backend native --release\` for optimized builds. For full debug information, sanitizers, loops and benchmarks, install LLVM's development files of clang's version and run this again."
fi
case ":$PATH:" in
  *":$bin:"*) ;;
  *) echo "$bin isn't on your PATH yet" ;;
esac
