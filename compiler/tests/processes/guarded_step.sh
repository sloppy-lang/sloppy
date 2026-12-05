#!/usr/bin/env bash
# A script that guarded.sh runs, with a guard of its own, as a step of test.sh has.
guard_seconds=${GUARDED_LIMIT:-60}
. "$(dirname "$0")/../guard.sh"
case $1 in
passes) exit 0 ;;
fails) exit 3 ;;
leaves)
    setsid sleep 1000 &
    exit 0
    ;;
hangs)
    setsid sleep 1000 &
    : >"$PROC_READY"
    sleep 1000
    ;;
esac
