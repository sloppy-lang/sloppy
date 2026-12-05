#!/usr/bin/env bash
# Checks the grammar against the compiler's lexer, over every .slop file in the repository. It runs the grammar as VS Code does, with the two packages VS Code
# uses for that, which the extension doesn't ship: `test.sh DIRECTORY` installs them there once. Runs from anywhere, with no display.
set -u
guard_seconds=600
. "$(dirname "$0")/../../../compiler/tests/guard.sh"
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
tools=${1:?usage: test.sh DIRECTORY, for what it needs from npm}
mkdir -p "$tools"
tools=$(cd "$tools" && pwd)
if ! command -v node >/dev/null || ! command -v npm >/dev/null; then
    skip_all "editors/vscode/tests: this needs node and npm"
fi
if [ ! -d "$tools/node_modules/vscode-textmate" ] && ! (cd "$tools" && npm install --silent --no-save --no-audit --no-fund vscode-textmate@9.2.0 vscode-oniguruma@2.0.1); then
    skip_all "editors/vscode/tests: npm couldn't get what this needs, which is the only thing here that wants the network"
fi

cd "$root/compiler" || exit 1
mkdir -p build
odin build ../editors/vscode/tests/dump_tokens -out:build/dump_tokens -debug || exit 1
cd "$root" || exit 1
find compiler editors examples benchmarks spikes -name '*.slop' -not -path '*/build/*' | sort >"$tools/files"
xargs compiler/build/dump_tokens <"$tools/files" >"$tools/dump" || exit 1
NODE_PATH=$tools/node_modules node "$here/compare.js" "$tools/dump" editors/vscode/syntaxes/sloppy.tmLanguage.json
