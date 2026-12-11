#!/usr/bin/env bash
# `Decimal`: the tests in tests/decimal/decimal.slop under ASan and UBSan with leak checking, and then with --release, including the cross-check
# against Python's `decimal` on cases.txt. Then that a program with no `Decimal` has none of its C.
set -u
guard_seconds=300
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
work=$PWD/build/decimal
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$PWD/build/xdg}
export SLOPPY_CHECK_LEAKS=1
rm -rf "$work"
mkdir -p "$work"

test_area="decimal"

for flavour in sanitize release; do
    build/sloppy test "--$flavour" tests/decimal/decimal.slop >"$work/out" 2>&1
    code=$?
    if [ "$code" -eq 0 ] && grep -q ', 0 failed' "$work/out" && grep -q '^cross-checked' "$work/out" && ! grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked ' "$work/out"; then
        pass "$flavour: $(tail -1 "$work/out")"
    else
        fail "$flavour: exit code $code"
        grep -v '^ok \|: panic: ' "$work/out" | cut -c1-400 | sed 's/^/  | /' | head -40
    fi
done

# On the wire: JSON, TOML, YAML, CSV, config and OpenAPI.
build/sloppy test --sanitize tests/decimal/wire.slop >"$work/wire" 2>&1
code=$?
if [ "$code" -eq 0 ] && grep -q ', 0 failed' "$work/wire" && ! grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked ' "$work/wire"; then
    pass "wire: $(tail -1 "$work/wire")"
else
    fail "wire: exit code $code"
    grep -v '^ok ' "$work/wire" | cut -c1-400 | sed 's/^/  | /' | head -40
fi
# A body of decimals whose exponents make each far longer than its text is refused, in memory and time in proportion to it: built from master, its
# 95 KB bodies were read, written back as 655 MB, and peaked at 927 MB in 2.4 s.
if build/sloppy build --release -o "$work/hostile" tests/decimal/hostile.slop >"$work/err" 2>&1; then
    started=$(date +%s%N)
    (ulimit -v 2000000; timeout 20 "$work/hostile") >"$work/hostile.out" 2>&1
    took=$(( ($(date +%s%N) - started) / 1000000 ))
    peak=$(sed -n 's/^peak \([0-9]*\) kB$/\1/p' "$work/hostile.out")
    if [ "$(grep -c ' refused, 0 bytes written back, 0 with 1 added$' "$work/hostile.out")" = 4 ] && [ -n "$peak" ] && [ "$peak" -lt 32768 ] && [ "$took" -lt 1000 ]; then
        pass "a hostile body of decimals: refused, peak ${peak} kB, ${took} ms"
    else
        fail "a hostile body of decimals: peak ${peak:-?} kB, ${took} ms"
        cut -c1-300 "$work/hostile.out" | sed 's/^/  | /' | head -10
    fi
else
    fail "hostile.slop doesn't build"
    sed 's/^/  | /' "$work/err" | head -20
fi
# Valid JSON is read straight into a `Decimal`, from a number's text, with no tree in between.
build/sloppy emit-c --tests tests/decimal/wire.slop >"$work/wire.c" 2>"$work/err"
check "JSON is read into a Decimal directly" grep -q 'sl_json_in_number_or_text(' "$work/wire.c"

# A function that only computes is lent a `MutList`'s items in place, with no count of their own: decimal.slop's test of it runs under --sanitize.
build/sloppy emit-c tests/decimal/lend.slop >"$work/lend.c" 2>"$work/err"
check "a function that only computes is lent a MutList's items" grep -q '_f_sizes_lent(sl_v[0-9]*->items\[sl_i[0-9]*\], sl_v[0-9]*->items\[sl_i[0-9]*\])' "$work/lend.c"

build/sloppy emit-c tests/image/plain.slop >"$work/plain.c" 2>"$work/err"
check "a program with no Decimal has none of it" [ -s "$work/plain.c" ] && check "not even its header" sh -c "! grep -q 'sl_decimal\|SlDecimal' '$work/plain.c'"
# Settings and a tool's own arguments write a `Decimal` out in full before it's read, as an operator's is trusted, and only where one is read.
build/sloppy emit-c tests/run/config.slop >"$work/config.c" 2>"$work/err"
build/sloppy emit-c tests/run/cli.slop >"$work/cli.c" 2>>"$work/err"
build/sloppy emit-c tests/decimal/settings.slop >"$work/settings.c" 2>>"$work/err"
check "settings and arguments with no Decimal write none out" sh -c "[ -s '$work/config.c' ] && [ -s '$work/cli.c' ] && ! grep -q 'writtenOut' '$work/config.c' '$work/cli.c'"
check "with one, they do" sh -c "[ \$(grep -c 'f___writtenOut(' '$work/settings.c') -ge 2 ] && grep -q 'f_widened' '$work/settings.c'"

# SQLite's decimal extension is linked into a program whose schema has a decimal column, and into no other SQLite program.
build/sloppy build -o "$work/sqlite_plain" tests/run/sqlite_where.slop >"$work/err" 2>&1
build/sloppy build -o "$work/sqlite_decimal" tests/run/sqlite_decimal.slop >>"$work/err" 2>&1
check "a SQLite program with no decimal column links none of the extension" sh -c "[ -s '$work/sqlite_plain' ] && ! nm '$work/sqlite_plain' | grep -q 'sl_sqlite_decimal_open\|decimalCollFunc'"
check "one with a decimal column links it" sh -c "nm '$work/sqlite_decimal' | grep -q ' T sl_sqlite_decimal_open'"

rm -rf "$work"
if [ "$failures" -gt 0 ]; then
    echo "FAILED tests/decimal: $failures"
    exit 1
fi
echo "ok tests/decimal"
