#!/usr/bin/env bash
# Tests the Redis client on a real Redis, under ASan and UBSan with leak checks. The Redis is a throwaway container from a fixture in tests/main.slop, with little memory or CPU.
set -euo pipefail
guard_seconds=300
. "$(dirname "$0")/../../compiler/tests/guard.sh"
here=$(cd "$(dirname "$0")" && pwd)
compiler=$(cd "$here/../../compiler" && pwd)
sloppy=${SLOPPY:-$compiler/build/sloppy}

docker info >/dev/null 2>&1 || skip_all "redis: no Docker"

out=$(mktemp)
cd "$here"
SLOPPY_CHECK_LEAKS=1 "$sloppy" test --sanitize tests >"$out"
diff -u <(cat "$here/tests/expected.txt"; printf 'ok      the client on a real Redis\n1 passed, 0 failed\n') "$out"
echo "ok redis: all as expected"
