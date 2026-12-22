#!/bin/sh
# Stands in for a C compiler that never finishes, and has started something of its own, as cc does with cc1 and ld. A build asks a clang what it
# builds for before it compiles anything: with PROC_CLANG, a real one, it's that which answers.
[ -n "$PROC_CLANG" ] && [ "$1" = -dumpmachine ] && exec "$PROC_CLANG" "$@"
sleep 1000 &
: >"$PROC_READY"
wait
