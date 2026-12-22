#!/usr/bin/env bash
# Unicode text in the prelude: the tests in tests/unicode/unicode.slop, then conform.slop on the UCD's NormalizationTest.txt and GraphemeBreakTest.txt, which are
# here as the UCD has them (Unicode 17.0.0, under LICENSE-Unicode.txt; runtime/sl_unicode_gen.py copies them). All of it under ASan and UBSan with leak
# checking, and then with --release, whose free lists ASan bypasses. Then what a program pays: nothing without these functions, nothing for one that asks
# for `ascii:`, whose constant parameter the C compiler takes the branch on, and only what it calls with them: `lower`'s case tables, and no other's.
set -u
guard_seconds=600
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
work=$PWD/build/unicode
rm -rf "$work"
mkdir -p "$work"
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$PWD/build/xdg}
export SLOPPY_CHECK_LEAKS=1

test_area="unicode"
clean() { ! grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked ' "$1"; }

for flavour in sanitize release; do
    build/sloppy test "--$flavour" tests/unicode/unicode.slop >"$work/out" 2>&1
    code=$?
    if [ "$code" -eq 0 ] && grep -q ', 0 failed' "$work/out" && clean "$work/out"; then
        pass "$flavour: $(tail -1 "$work/out")"
    else
        fail "$flavour: exit code $code"
        grep -v '^ok ' "$work/out" | cut -c1-400 | sed 's/^/  | /' | head -40
    fi

    build/sloppy build "--$flavour" -o "$work/conform" tests/unicode/conform.slop || exit 1
    for part in normalization graphemes; do
        timeout -k 5 300 "$work/conform" "$part" tests/unicode >"$work/said" 2>&1
        code=$?
        if [ "$code" -eq 0 ] && clean "$work/said"; then
            pass "$flavour: $(tail -1 "$work/said")"
        else
            fail "$flavour: $part, with exit code $code"
            tail -20 "$work/said" | cut -c1-400
        fi
    done
done

# None of it in a program that doesn't call it: a plain server reaches no case change or trim, neither the prelude's own respelling nor http's.
carried build/sloppy tests/image/plain.slop "$work/plain.carries"
check "plain has none of it" [ -s "$work/plain.carries" ] && check "plain has not even a name" sh -c "! grep -q 'sl_unicode\|sl_grapheme' '$work/plain.carries'"
# And none in one that asks for `ascii:` only, even though the one function both ask of is generated whole: the parameter is a constant at the
# call, and a release build's one C file holds the runtime and the program together, so the C compiler leaves the other branch out.
build/sloppy build --release -g -o "$work/hello" tests/unicode/hello.slop >"$work/err" 2>&1 || { cat "$work/err"; exit 1; }
nm "$work/hello" >"$work/symbols"
check "ascii asks for none of it" sh -c "! grep -q 'sl_unicode\|sl_grapheme\|sl_uc_' '$work/symbols'"
check "ascii upper and trim work" sh -c "[ \"\$('$work/hello')\" = 'STRAßE' ]"
# While `lower` and `upper` themselves carry the case tables, and not normalization's or the graphemes'.
build/sloppy build --release -g -o "$work/lower" tests/unicode/lower.slop >"$work/err" 2>&1 || { cat "$work/err"; exit 1; }
nm "$work/lower" >"$work/symbols"
check "lower has the case tables" grep -q 'sl_uc_case_records' "$work/symbols"
check "lower has no other tables" sh -c "! grep -q 'sl_uc_decomp\|sl_uc_ccc\|sl_uc_compose\|sl_uc_grapheme\|sl_uc_props' '$work/symbols'"
check "lower says ß is SS" sh -c "[ \"\$('$work/lower' Straße)\" = 'straße STRASSE' ]"

rm -rf "$work"
if [ "$failures" -gt 0 ]; then
    echo "FAILED tests/unicode: $failures"
    exit 1
fi
echo "ok tests/unicode"
