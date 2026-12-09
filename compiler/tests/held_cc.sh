# Stands in for a C compiler that holds a build at the worst time. With SLOPPY_HELD_UNTIL set, a compile of a program's own C, in the cache's
# `programs`, makes `$SLOPPY_HELD_UNTIL.waiting` and doesn't start until the file SLOPPY_HELD_UNTIL names is there, or SLOPPY_HELD_SECONDS have
# gone (10 unless it says). Without it, it's clang. So one build can be held while others of the same program, with the same C compiler and so the
# same cache, go on.
source=
previous=
for arg in "$@"; do
    [ "$previous" = "-c" ] && source=$arg
    previous=$arg
done
if [ -n "${SLOPPY_HELD_UNTIL:-}" ]; then
    case "$source" in
    */programs/*)
        : >"$SLOPPY_HELD_UNTIL.waiting"
        tenths=$((${SLOPPY_HELD_SECONDS:-10} * 10))
        while [ ! -e "$SLOPPY_HELD_UNTIL" ] && [ "$tenths" -gt 0 ]; do
            sleep 0.1
            tenths=$((tenths - 1))
        done
        ;;
    esac
fi
exec clang "$@"
