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
# Valid JSON is read straight into a `Decimal`, from a number's text, with no tree in between.
build/sloppy emit-c --tests tests/decimal/wire.slop >"$work/wire.c" 2>"$work/err"
check "JSON is read into a Decimal directly" grep -q 'sl_json_in_number_or_text(' "$work/wire.c"

# A function that only computes is lent a `MutList`'s items in place, with no count of their own: decimal.slop's test of it runs under --sanitize.
build/sloppy emit-c tests/decimal/lend.slop >"$work/lend.c" 2>"$work/err"
check "a function that only computes is lent a MutList's items" grep -q '_f_sizes_lent(sl_v[0-9]*->items\[sl_i[0-9]*\], sl_v[0-9]*->items\[sl_i[0-9]*\])' "$work/lend.c"

build/sloppy emit-c tests/image/plain.slop >"$work/plain.c" 2>"$work/err"
check "a program with no Decimal has none of it" [ -s "$work/plain.c" ] && check "not even its header" sh -c "! grep -q 'sl_decimal\|SlDecimal' '$work/plain.c'"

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
