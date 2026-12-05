#!/usr/bin/env bash
# Runs programs in the built site, in a headless Chrome with no window: see run.mjs. `bun run toolchain`, `bun run wasm` and
# `bun run build` come first. Nothing of this session reaches the browser or what it starts: no display, no bus, and a home
# directory of its own in .astro/, which is also where the browser's profile and the native compiler's cache go.
#
#   tests/run.sh           every check, and the times at the end. run.mjs has what else it takes
#   CHROME=/path/to/chrome tests/run.sh
set -euo pipefail
from=$PWD
cd "$(dirname "$0")/.."
chrome=${CHROME:-$HOME/.cache/ms-playwright/chromium_headless_shell-1217/chrome-headless-shell-linux64/chrome-headless-shell}
[ -x "$chrome" ] || { echo "there's no Chrome at $chrome: CHROME names another" >&2; exit 1; }
[ -f dist/toolchain/toolchain.json ] || { echo "dist/ has no toolchain: bun run toolchain, then bun run build" >&2; exit 1; }
node=$(command -v node)
home=$PWD/.astro/tests/home
mkdir -p "$home"
exec env -i HOME="$home" PATH="$(dirname "$node"):/usr/bin:/bin" CHROME="$chrome" FROM="$from" "$node" tests/run.mjs "$@"
