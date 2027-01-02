#!/usr/bin/env bash
# Passes, unless a file by its name in build/fails has how many more times it fails.
guard_seconds=60
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.." || exit 1
left=$(cat "build/fails/$1" 2>/dev/null || echo 0)
[ "$left" -le 0 ] || echo $((left - 1)) >"build/fails/$1"
check "$1 $([ "$left" -le 0 ] && echo passed || echo failed)" test "$left" -le 0
finish_tests
