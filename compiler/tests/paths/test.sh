#!/usr/bin/env bash
# `import std/paths` and `fs.glob`: the tests in tests/paths/paths.slop under ASan and UBSan with leak checking, and then with --release, whose free lists ASan
# bypasses. The globs read a tree each run makes under build/paths, and nothing else.
set -u
guard_seconds=300
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
work=$PWD/build/paths
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$PWD/build/xdg}
export SLOPPY_CHECK_LEAKS=1

test_area="paths"

for flavour in sanitize release; do
    rm -rf "$work"
    mkdir -p "$work/tree"
    PATHS_TEST_DIR=$work/tree build/sloppy test "--$flavour" tests/paths/paths.slop >"$work/out" 2>&1
    code=$?
    if [ "$code" -eq 0 ] && grep -q ', 0 failed' "$work/out" && ! grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked ' "$work/out"; then
        pass "$flavour: $(tail -1 "$work/out")"
    else
        fail "$flavour: exit code $code"
        grep -v '^ok ' "$work/out" | cut -c1-400 | sed 's/^/  | /' | head -40
    fi
done

carried build/sloppy tests/image/plain.slop "$work/plain.carries"
check "a program that doesn't import it has none of it" [ -s "$work/plain.carries" ] && check "not even a name" sh -c "! grep -q '\bglob\|pathParts' '$work/plain.carries'"

chmod -R u+rwx "$work" 2>/dev/null
rm -rf "$work"
if [ "$failures" -gt 0 ]; then
    echo "FAILED tests/paths: $failures"
    exit 1
fi
echo "ok tests/paths"
