#!/usr/bin/env bash
# `import std/html` for reading: the tests in tests/html/html.slop, then conform.slop on web-platform-tests' tree-construction cases in tree/, whose answers
# are tree.expect, and on those and the pages in pages/ cut, flipped and spliced. All of it under ASan and UBSan with leak checking, and then with --release,
# whose free lists ASan bypasses. SLOPPY_HTML_FUZZ says how many pages to fuzz with under the sanitizers, and --release gets five times that. Then that a
# program with `html` only for its templates, or without it, has none of the reader in it.
set -u
guard_seconds=600
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
work=$PWD/build/html
rm -rf "$work"
mkdir -p "$work"
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$PWD/build/xdg}
export SLOPPY_CHECK_LEAKS=1

test_area="html"
clean() { ! grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked ' "$1"; }

fuzz=${SLOPPY_HTML_FUZZ:-20000}
for flavour in --sanitize --release; do
    build/sloppy test "$flavour" tests/html/html.slop >"$work/out" 2>&1
    code=$?
    if [ "$code" -eq 0 ] && grep -q ', 0 failed' "$work/out" && clean "$work/out"; then
        pass "$flavour: $(tail -1 "$work/out")"
    else
        fail "$flavour: exit code $code"
        grep -v '^ok \|panic: `' "$work/out" | cut -c1-400 | sed 's/^/  | /' | tail -40
    fi

    build/sloppy build "$flavour" -o "$work/conform" tests/html/conform.slop || exit 1
    timeout -k 5 120 "$work/conform" tree tests/html/tree >"$work/said" 2>"$work/err"
    code=$?
    if [ "$code" -eq 0 ] && cmp -s "$work/said" tests/html/tree.expect && clean "$work/err"; then
        pass "$flavour: of web-platform-tests' tree-construction cases, $(cat "$work/err")"
    else
        fail "$flavour: the tree-construction cases, with exit code $code"
        diff tests/html/tree.expect "$work/said" | head -20
        tail -20 "$work/err"
    fi
    [ "$flavour" = --release ] && fuzz=$((fuzz * 5))
    timeout -k 5 600 "$work/conform" fuzz "$fuzz" 1 tests/html/tree tests/html/pages >"$work/fuzzed" 2>&1
    code=$?
    if [ "$code" -eq 0 ] && clean "$work/fuzzed"; then
        pass "$flavour: $(tail -1 "$work/fuzzed")"
    else
        fail "$flavour: fuzzing, with exit code $code"
        tail -c 3000 "$work/fuzzed"
    fi
done

carried build/sloppy tests/image/plain.slop "$work/plain.carries"
check "a program that doesn't import it has none of it" [ -s "$work/plain.carries" ] && check "not even a name" sh -c "! grep -q 'ENTIT\|Parser\|sanitize' '$work/plain.carries'"
carried build/sloppy tests/run/html_fragments.slop "$work/fragments.carries"
check "a program with html for its templates has none of the reader" [ -s "$work/fragments.carries" ] && check "not even a name" sh -c "! grep -q 'ENTIT\|Parser\|sanitize' '$work/fragments.carries'"

rm -rf "$work"
if [ "$failures" -gt 0 ]; then
    echo "FAILED tests/html: $failures"
    exit 1
fi
echo "ok tests/html"
