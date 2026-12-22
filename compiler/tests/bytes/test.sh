#!/usr/bin/env bash
# `Bytes` across the C boundary from a package of a program's own, and `MutBytes`.
#
# project/main.slop runs under ASan with leak checking, in --release and under ThreadSanitizer. Then C that breaks the rules in ways only another process can
# show: room returned from its middle, and a lent pointer kept and read after it was freed, which ASan reports. tests/run/mut_bytes.slop runs under ASan, on
# the free lists, and in --release, one that runs out of memory panics, and what can't be done with a `MutBytes` is refused.
set -u
guard_seconds=900
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
work=$PWD/build/bytes
rm -rf "$work"
mkdir -p "$work"
test_area="bytes"
export SLOPPY_CHECK_LEAKS=1

# Builds a program, leaving it at $work/program, or $code at `build` if it didn't build.
built() { # how to build it, then its source
    code=0
    build/sloppy build $1 -o "$work/program" "$2" 2>"$work/build.err" || code=build
}

# Runs it with these arguments, leaving what it printed in $work/out, its stderr in $work/err and how it ended in $code.
runs() {
    "$work/program" "$@" >"$work/out" 2>"$work/err"
    code=$?
}

# What it printed is what its `// expect:` lines say, and nothing went wrong under the sanitizers. If not, it shows how.
as_expected() { # the source with the `// expect:` lines
    sed -n 's,^.*// expect: ,,p' "$1" | diff - "$work/out" >"$work/diff" && [ "$code" = 0 ] && ! grep -q 'Sanitizer\|runtime error\|leaked' "$work/err" && return 0
    echo "exit $code" | cat - "$work/diff" "$work/build.err" "$work/err" | sed 's/^/  | /' | head -40
    return 1
}

# It panicked, saying this.
panicked() { # what it said
    [ "$code" = 101 ] && grep -qF "panic: $1" "$work/err" && return 0
    echo "exit $code" | cat - "$work/err" | sed 's/^/  | /' | head -20
    return 1
}

project=tests/bytes/project
expected=$project/main.slop
built --sanitize "$project"
[ "$code" = 0 ] && runs
check "to C and back: empty, with 0 bytes in the middle, 64 MiB, on the pool while cancelled, and C that breaks the rules, under ASan" as_expected "$expected"
[ "$code" = build ] || {
    # The room is lost, as nothing knows where it starts, which is the leak this would report.
    ASAN_OPTIONS=detect_leaks=0 runs middle
    check "room returned from its middle is a panic" panicked "\`blob_from_the_middle\` returned bytes that \`sl_bytes_alloc\` didn't make"
    # On musl, `--sanitize` has no ASan, and nothing else can see this.
    if grep -qa __asan_init "$work/program"; then
        runs keep
        check "and ASan sees C read a pointer it was lent after the call" grep -q "heap-use-after-free" "$work/err"
    else
        skip "no ASan here to see C read a pointer it was lent after the call"
    fi
}

built --release "$project"
[ "$code" = 0 ] && runs
check "to C and back in --release" as_expected "$expected"
[ "$code" = build ] || {
    runs middle
    check "room returned from its middle is a panic there too" panicked "\`blob_from_the_middle\` returned bytes"
}

# ThreadSanitizer needs glibc, so a musl build has nothing to run this with.
if build/sloppy build --tsan -o "$work/program" "$project" 2>"$work/build.err"; then
    TSAN_OPTIONS="halt_on_error=0 exitcode=66" runs
    check "no races between the task that lends and the pool that reads and makes" as_expected "$expected"
else
    skip "ThreadSanitizer isn't available here: $(head -1 "$work/build.err")"
fi

# Under ASan every object is malloc's, so it runs on the free lists too, where a `MutBytes` is a string's object with a word more after it.
for flavour in --sanitize "" --release; do
    built "$flavour" tests/run/mut_bytes.slop
    [ "$code" = 0 ] && runs
    check "MutBytes${flavour:+ with $flavour}: pushed, read back, set, sliced, frozen with and without a copy, looped over, and what panics" as_expected tests/run/mut_bytes.slop
done

# Out of memory, with the address space limited, which ASan can't run in, and the stack's limit at 8 MiB, as a larger one that isn't unlimited is set
# aside for each thread.
for flavour in "" --release; do
    built "$flavour" tests/bytes/no_memory.slop
    [ "$code" = 0 ] && {
        (ulimit -s 8192 && ulimit -v 600000 && exec "$work/program") >"$work/out" 2>"$work/err"
        code=$?
    }
    check "a MutBytes that can't get memory panics, and it's caught${flavour:+, with $flavour}" as_expected tests/bytes/no_memory.slop
done

build/sloppy check tests/err/mut_bytes.slop >"$work/refused" 2>&1
check "a MutBytes can't be made from a string, read as one, or shared" bash -c "grep -q 'only the prelude can make one' '$work/refused' && grep -q 'only the prelude.s to see' '$work/refused' && grep -q 'an .Atom. can.t hold .MutBytes.' '$work/refused'"

# A program that doesn't pass `Bytes` to C or use a `MutBytes` has none of it.
carried build/sloppy tests/run/basics.slop "$work/basics.carries"
check "and a program that uses neither has nothing of them" bash -c "[ -s '$work/basics.carries' ] && ! grep -q 'MutBytes\|sl_bytes_adopt\|sl_mutbytes' '$work/basics.carries'"

finish_tests
