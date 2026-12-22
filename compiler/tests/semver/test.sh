#!/usr/bin/env bash
# `import std/semver`: the tests in tests/semver/semver.slop under ASan and UBSan with leak checking, and then with --release, whose free lists ASan bypasses.
set -u
guard_seconds=300
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
work=$PWD/build/semver
rm -rf "$work"
mkdir -p "$work"
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$PWD/build/xdg}
export SLOPPY_CHECK_LEAKS=1

test_area="semver"

for flavour in sanitize release; do
    build/sloppy test "--$flavour" tests/semver/semver.slop >"$work/out" 2>&1
    code=$?
    if [ "$code" -eq 0 ] && grep -q ', 0 failed' "$work/out" && ! grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked ' "$work/out"; then
        pass "$flavour: $(tail -1 "$work/out")"
    else
        fail "$flavour: exit code $code"
        grep -v '^ok ' "$work/out" | cut -c1-400 | sed 's/^/  | /' | head -40
    fi
done

carried build/sloppy tests/image/plain.slop "$work/plain.carries"
check "a program that doesn't import it has none of it" [ -s "$work/plain.carries" ] && check "not even a name" sh -c "! grep -qi 'semver\|VersionRange' '$work/plain.carries'"

rm -rf "$work"
if [ "$failures" -gt 0 ]; then
    echo "FAILED tests/semver: $failures"
    exit 1
fi
echo "ok tests/semver"
