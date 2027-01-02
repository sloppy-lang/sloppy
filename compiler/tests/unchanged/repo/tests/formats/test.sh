#!/usr/bin/env bash
# A step that asks the compiler for what isn't a program or about one, which can't be asked again.
guard_seconds=60
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.." || exit 1
tests/counted/test.sh formats || fail "it was told to"
check "a program is formatted" build/sloppy fmt --check tests/thing/says.slop
finish_tests
