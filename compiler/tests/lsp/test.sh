#!/usr/bin/env bash
# `sloppy lsp`, by talking to it: see client.py. `test.sh [CASE...]` runs just those.
set -u
guard_seconds=600
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
if [ "$(uname)" != Linux ]; then
    skip_all "tests/lsp: this looks in /proc"
fi
if ! command -v python3 >/dev/null; then
    skip_all "tests/lsp: this needs python3 to play an editor"
fi
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$PWD/build/xdg}
work=$PWD/build/lsp
rm -rf "$work"
mkdir -p "$work"
python3 tests/lsp/client.py build/sloppy "$work" "$@"
code=$?
if command -v nvim >/dev/null && [ "$#" -eq 0 ]; then
    mkdir -p "$work/nvim"
    # With nothing of the user's: `-u NONE` reads no configuration, and this is where its log goes.
    XDG_STATE_HOME=$work/nvim timeout -k 5 60 nvim --headless -u NONE -i NONE -n -l tests/lsp/nvim.lua "$PWD/build/sloppy" "$work/nvim" || code=1
    echo
fi
exit "$code"
