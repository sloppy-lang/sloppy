#!/usr/bin/env bash
# `import std/money`: the tests in tests/money/money.slop, sql.slop, columns.slop, pairs.slop, rules.slop and guards.slop under ASan and UBSan with leak checking, and then with --release, whose free lists
# ASan bypasses. Then that a literal with too many places doesn't compile, what money's rules in queries say, what OpenAPI says of one, and that a program pays only for what it uses.
set -u
guard_seconds=300
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
work=$PWD/build/money
rm -rf "$work"
mkdir -p "$work"
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$PWD/build/xdg}
export SLOPPY_CHECK_LEAKS=1

test_area="money"

for file in money sql columns pairs rules guards; do
    for flavour in sanitize release; do
        build/sloppy test "--$flavour" "tests/money/$file.slop" >"$work/out" 2>&1
        code=$?
        if [ "$code" -eq 0 ] && grep -q ', 0 failed' "$work/out" && ! grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked ' "$work/out"; then
            pass "$file, $flavour: $(tail -1 "$work/out")"
        else
            fail "$file, $flavour: exit code $code"
            grep -v '^ok \|: panic: ' "$work/out" | cut -c1-400 | sed 's/^/  | /' | head -40
        fi
    done
done

# Each `// error:` in places.slop is what the build says at that line, as the rule is asked while the program is built.
build/sloppy check --machine tests/money/places.slop >"$work/places" 2>&1
grep -n '// error: ' tests/money/places.slop | sed 's/^\([0-9]*\):.*\/\/ error: /\1\t/' >"$work/want"
cut -f3,6 "$work/places" >"$work/got"
check "a literal with more places than its currency doesn't compile, in the rule's words" cmp -s "$work/want" "$work/got"
if ! cmp -s "$work/want" "$work/got"; then diff "$work/want" "$work/got" | sed 's/^/  | /'; fi

# What money's rules refuse in a query, each with its help, as rules.expect has them: the errors' lines are tests/err's to check, and their help is here.
for f in sql_money sqlite_money sql_currency_forms; do
    echo "# tests/err/$f.slop"
    build/sloppy check --machine "tests/err/$f.slop" 2>&1 | cut -f3,6,7
done >"$work/rules"
check "each query money's rules refuse says what to write instead" cmp -s tests/money/rules.expect "$work/rules"
if ! cmp -s tests/money/rules.expect "$work/rules"; then diff tests/money/rules.expect "$work/rules" | sed 's/^/  | /'; fi

build/sloppy run tests/money/openapi.slop >"$work/openapi.json" 2>&1
check "OpenAPI: Money is the object it's written as" grep -q '"\$ref": "#/components/schemas/MoneyOnWire"' "$work/openapi.json"
check "OpenAPI: the amount is decimal text" sh -c "grep -A3 '\"amount\"' '$work/openapi.json' | grep -q '\"format\": \"decimal\"'"
check "OpenAPI: the currency is one of 165 codes" [ "$(sed -n '/"Currency": {/,/]/p' "$work/openapi.json" | grep -c '"[A-Z][A-Z][A-Z]"')" -eq 165 ]

carried build/sloppy tests/image/plain.slop "$work/plain.carries"
check "a program that doesn't import it has none of it" [ -s "$work/plain.carries" ] && check "not even a name" sh -c "! grep -q 'MoneyOnWire\|CurrencyMismatch\|byCode' '$work/plain.carries'"
# The table of codes is built only for a program that reads a code.
carried build/sloppy tests/money/literal.slop "$work/literal.carries"
check "a program that reads no code has no table of them" sh -c "[ -s '$work/literal.carries' ] && ! grep -q '^fn byCode$' '$work/literal.carries'"
# These two are test files, each made a program here by a `main` that reads what its tests read.
{ cat tests/money/sql.slop; printf '\nfn main() {\n  let db = Db.open(":memory:").expect("open")\n  db.migrate().expect("migrate")\n  print("${load(db).isOk()}")\n}\n'; } >"$work/reads.slop"
carried build/sloppy "$work/reads.slop" "$work/reads.carries"
check "one that reads a code has it" grep -qx 'fn byCode' "$work/reads.carries"
# And the table by number only for one that reads a number, as columns.slop does from an `integer` column.
check "one that reads only codes has no table of numbers" sh -c "[ -s '$work/reads.carries' ] && ! grep -qx 'fn byNumber' '$work/reads.carries'"
{ cat tests/money/columns.slop; printf '\nfn main() {\n  let db = opened()\n  print(failure(db.sql { select num from cc_prices where id = 2 }))\n}\n'; } >"$work/numbers.slop"
carried build/sloppy "$work/numbers.slop" "$work/numbers.carries"
check "one that reads a number has it" grep -qx 'fn byNumber' "$work/numbers.carries"

rm -rf "$work"
if [ "$failures" -gt 0 ]; then
    echo "FAILED tests/money: $failures"
    exit 1
fi
echo "ok tests/money"
