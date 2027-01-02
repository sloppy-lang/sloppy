#!/usr/bin/env bash
# A step that leaves out one of its checks, as what that takes isn't here. It also uses something of the kit.
guard_seconds=60
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.." || exit 1
tests/counted/test.sh partly || fail "it was told to"
check "a program checks" build/sloppy check tests/thing/says.slop
check "the kit is there" test -s build/kit/runtime/link.txt
if command -v second-opinion >/dev/null; then pass "and something else says so too"; else skip "a second opinion: there's no second-opinion here"; fi
finish_tests
