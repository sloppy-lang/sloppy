#!/usr/bin/env bash
# Builds the compiler from this checkout and puts it on your PATH. What's installed is only replaced once the new one has been built and runs.
#
#   ./install.sh                         into ~/.local/bin
#   SLOPPY_BIN=/some/dir ./install.sh    into there
#
# It needs Odin to build and, once installed, clang, or SLOPPY_CC=gcc.
set -euo pipefail

bin=${SLOPPY_BIN:-$HOME/.local/bin}
cd "$(dirname "$(readlink -f "$0")")/compiler"

ODIN_AT_LEAST=2026-10 # as CONTRIBUTING.md says
if ! command -v odin >/dev/null; then
  echo "install.sh: it takes Odin dev-$ODIN_AT_LEAST or newer to build the compiler: https://odin-lang.org" >&2
  exit 1
fi
# `odin version` says `odin version dev-2026-10:84bc3fc21`. One that says something else is let through, and the build says what's wrong.
odin_is=$(odin version 2>/dev/null | sed -n 's/.*dev-\([0-9][0-9][0-9][0-9]-[0-9][0-9]\).*/\1/p')
if [ -n "$odin_is" ] && [[ "$odin_is" < "$ODIN_AT_LEAST" ]]; then
  echo "install.sh: this Odin is dev-$odin_is, and the compiler needs dev-$ODIN_AT_LEAST or newer: https://odin-lang.org" >&2
  exit 1
fi
cc=${SLOPPY_CC:-clang}
if ! command -v "${cc%% *}" >/dev/null; then
  if [ -n "${SLOPPY_CC:-}" ]; then
    echo "install.sh: SLOPPY_CC says \`$SLOPPY_CC\`, and there's no such program. The compiler builds programs with it." >&2
  else
    echo "install.sh: there's no clang, which the compiler builds programs with. Install clang, or set SLOPPY_CC=gcc to use gcc." >&2
  fi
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
odin build src -out:build/sloppy-install -o:speed -source-code-locations:filename -extra-linker-flags:-Wl,-S ${defines[@]+"${defines[@]}"}
build/sloppy-install version >/dev/null

# A rename, so a program that's using the old one goes on using it, and nothing ever sees half a file.
cp build/sloppy-install "$bin/.sloppy.$$"
mv -f "$bin/.sloppy.$$" "$bin/sloppy"

# The kit `--backend native` and `--backend llvm` build with, where the compiler looks for it: ../lib/sloppy/kit from where it is. The C backend
# doesn't need it, so a machine that can't build it still gets the compiler.
kit=$(dirname "$bin")/lib/sloppy/kit
if [ "$(uname -s)-$(uname -m)" = Linux-x86_64 ]; then
  if kit/build.sh; then
    mkdir -p "$kit.new.$$"
    cp -R build/kit/. "$kit.new.$$"
    rm -rf "$kit.old.$$"
    [ ! -e "$kit" ] || mv "$kit" "$kit.old.$$"
    mv "$kit.new.$$" "$kit"
    rm -rf "$kit.old.$$"
  else
    echo "install.sh: the kit didn't build, as above, so \`--backend native\` and \`--backend llvm\` won't work; \`--backend c\`, the default, does"
  fi
fi
"$bin/sloppy" version
case ":$PATH:" in
  *":$bin:"*) ;;
  *) echo "$bin isn't on your PATH yet" ;;
esac
