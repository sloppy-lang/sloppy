#!/usr/bin/env bash
# What `http` says on standard error for a handler's error that isn't an `HttpError`: tests/http_errors/errors.slop under ASan and UBSan
# with leak checking, and then with --release, whose free lists ASan bypasses. Each line is a member of a union, one inside another, or an
# error that isn't a union, or one held as an interface, named by its type, then with its own `debug`, its own text or its fields, cut
# short where they're long, and never what's `Redacted` or what a type's own `debug` hides. One held as an interface is said as the type it
# holds would be, in the error or as it, so a `url.Url` held as `Shown` hides its password as it does when it's the error itself, and a
# `toString` with no `debug` says what it says, held or not. What the client is sent is the same for each.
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
quiet='Quiet { note: "plain", secret: *** }'
expected="$said Said: said its own words
$said Error: an error's message
$said $quiet
$said Said: said nested words
$said Error: a nested error
$said $quiet
$said Spoken: spoken aloud
$said Kinds.Gone { what: \"gone\" }
$said Told.Missing: told
$said Said: said alone
$said $quiet
$said Kinds.Late
$said Hidden { secret: *** }
$said Hidden { secret: *** }
$said $quiet
$said Plain: worded
$said Deep { name: \"6\", inner: Some(Deep { name: \"5\", inner: Some(…) }) }
$said Odd.Up { n: 1 }
$said Muted: muted
$said Hush.Loud: hushed
$said Carries { inner: leaky out loud, all: [leaky out loud, said w] }
$said Carries { inner: minded ***, all: [minded ***] }
$said Failed { user: \"u-42\", cause: \"db timed out\" }
$said url.Url: https://bob:***@example.com/x
$said url.Url: https://bob:***@example.com/x
$said Coded.Numbered(7)
$said xml.Position { line: 3, column: 7 }
$said Boxed<int> { inner: 7 }
$said Wrapped: https://bob:***@example.com/x
$said Wraps: minded ***
$said Carries { inner: minded ***, all: [] }
$said Wraps: minded ***
$said xml.Position { line: 3, column: 7 }"
# Ten of the list's thousand items, a hundred of each string's characters, and a thousand bytes in all, each cut said with `…`.
huge="$said Huge { items: [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, …], text: \"$(printf 'x%.0s' $(seq 100))…\", more: [\"$(printf '1%.0s' $(seq 100))…\", "
sent='sent: {"type":"about:blank","title":"Internal Server Error","status":500,"code":"internal"}'

for flavour in sanitize release; do
    if ! build/sloppy build "--$flavour" -o "$work/errors-$flavour" tests/http_errors/errors.slop >"$work/build-$flavour" 2>&1; then
        fail "$flavour: errors.slop didn't build"
        cut -c1-400 "$work/build-$flavour" | sed 's/^/  | /' | head -40
        continue
    fi
    timeout -k 5 60 "$work/errors-$flavour" >"$work/out-$flavour" 2>"$work/err-$flavour"
    code=$?
    check "$flavour: every request got a 500, exit code $code" sh -c "[ $code -eq 0 ] && [ \$(grep -c ' 500\$' '$work/out-$flavour') -eq 34 ]"
    is "$flavour: each was sent the same problem, which says nothing of the error" "$sent" "$(grep '^sent: ' "$work/out-$flavour")"
    is "$flavour: what each error says on standard error" "$expected" "$(grep -v 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked \|Huge {' "$work/err-$flavour")"
    long=$(grep -F 'Huge {' "$work/err-$flavour")
    check "$flavour: a huge error is cut short" sh -c '[ "${#1}" -le $((${#2} + 1 + 1000 + 3)) ] && case "$1" in "$3"*…) true ;; *) false ;; esac' _ "$long" "$said" "$huge"
    check "$flavour: nothing Redacted, nor what a type's own debug hides, is said" sh -c "! grep -q hunter2 '$work/err-$flavour'"
    check "$flavour: nothing leaked or broke" sh -c "! grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked ' '$work/err-$flavour'"
done

rm -rf "$work"
if [ "$failures" -gt 0 ]; then
    echo "FAILED tests/http_errors: $failures"
    exit 1
fi
echo "ok tests/http_errors"
