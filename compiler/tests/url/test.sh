#!/usr/bin/env bash
# `import std/url`: the tests in tests/url/url.slop under ASan and UBSan with leak checking, and then with --release, whose free lists ASan bypasses. Then the same questions put to
# this and to Python's urllib, as a second opinion, if there's a python3. No network, and nothing is fetched.
set -u
guard_seconds=600
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
work=$PWD/build/url
rm -rf "$work"
mkdir -p "$work"
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$PWD/build/xdg}
export SLOPPY_CHECK_LEAKS=1

test_area="url"

# A mutation run needs only the one.
for flavour in ${SLOPPY_URL_FLAVOURS:-sanitize release}; do
    build/sloppy test "--$flavour" tests/url/url.slop >"$work/out" 2>&1
    code=$?
    if [ "$code" -eq 0 ] && grep -q ', 0 failed' "$work/out" && ! grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked ' "$work/out"; then
        pass "$flavour: $(tail -1 "$work/out")"
    else
        fail "$flavour: exit code $code"
        grep -v '^ok ' "$work/out" | cut -c1-400 | sed 's/^/  | /' | head -40
    fi
done

carried build/sloppy tests/image/plain.slop "$work/plain.carries"
check "a program that doesn't import it has none of it" [ -s "$work/plain.carries" ] && check "not even a name" sh -c "! grep -q 'url_\|ipv6' '$work/plain.carries'"

if command -v python3 >/dev/null; then
    build/sloppy build --sanitize -o "$work/cross" tests/url/cross.slop || exit 1
    python3 -I tests/url/cross.py make >"$work/questions" || exit 1
    python3 -I tests/url/cross.py answer "$work/questions" >"$work/python" || exit 1
    "$work/cross" "$work/questions" >"$work/sloppy" 2>"$work/cross-err"
    code=$?
    asked=$(wc -l <"$work/questions")
    is "every question got an answer from each" "$asked $asked" "$(wc -l <"$work/python") $(wc -l <"$work/sloppy")"
    if [ "$code" -eq 0 ] && [ "$asked" -gt 1500 ] && cmp -s "$work/python" "$work/sloppy" && ! grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked ' "$work/cross-err"; then
        pass "urllib agrees on all $asked"
    else
        fail "urllib and this differ, or it failed with exit $code. Its answer comes first:"
        diff "$work/python" "$work/sloppy" | cut -c1-300 | head -20
        head -5 "$work/cross-err"
    fi
else
    echo "SKIPPED the second opinion: there's no python3"
fi

if [ "$failures" -gt 0 ]; then
    echo "FAILED tests/url: $failures"
    exit 1
fi
echo "ok tests/url"
