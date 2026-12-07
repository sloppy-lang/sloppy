#!/usr/bin/env bash
# What `http` says on standard error for a handler's error that isn't an `HttpError`: tests/http_errors/errors.slop under ASan and UBSan
# with leak checking, and then with --release, whose free lists ASan bypasses. Each line is a member of a union, one inside another, or an
# error that isn't a union, or one held as an interface, and none says what a value holds unless its type says how.
set -u
guard_seconds=300
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
work=$PWD/build/http_errors
rm -rf "$work"
mkdir -p "$work"
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$PWD/build/xdg}
export SLOPPY_CHECK_LEAKS=1

test_area="http errors"

said="a request failed, and it got a 500 because this isn't an \`HttpError\`:"
expected="$said said its own words
$said an error's message
$said Quiet
$said said nested words
$said a nested error
$said Quiet
$said spoken aloud
$said Kinds
$said told
$said said alone
$said Quiet
$said Kinds
$said a value held as \`Faulty\`
$said a value held as \`Faulty\`
$said Quiet
$said worded"

for flavour in sanitize release; do
    if ! build/sloppy build "--$flavour" -o "$work/errors-$flavour" tests/http_errors/errors.slop >"$work/build-$flavour" 2>&1; then
        fail "$flavour: errors.slop didn't build"
        cut -c1-400 "$work/build-$flavour" | sed 's/^/  | /' | head -40
        continue
    fi
    timeout -k 5 60 "$work/errors-$flavour" >"$work/out-$flavour" 2>"$work/err-$flavour"
    code=$?
    check "$flavour: every request got a 500, exit code $code" sh -c "[ $code -eq 0 ] && [ \$(grep -c ' 500\$' '$work/out-$flavour') -eq 16 ]"
    is "$flavour: what each error says on standard error" "$expected" "$(grep -v 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked ' "$work/err-$flavour")"
    check "$flavour: no secret is said" sh -c "! grep -q hunter2 '$work/err-$flavour'"
    check "$flavour: nothing leaked or broke" sh -c "! grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked ' '$work/err-$flavour'"
done

rm -rf "$work"
if [ "$failures" -gt 0 ]; then
    echo "FAILED tests/http_errors: $failures"
    exit 1
fi
echo "ok tests/http_errors"
