#!/usr/bin/env bash
# `import std/binary`'s reads, varints and floats, and numbers in other bases: tests/run/binary.slop, binary_reads.slop and radix.slop against their `// expect:`
# lines under ASan and UBSan with leak checks and in --release, then cross.slop against Python's `int(x, base)` and `struct` in cross.py. The run programs are
# checked by the compiler's own tests too, and are here so a mutation run has one script to run.
#
# For tests/mutate.sh, with the checks on lengths and overflow. From compiler/:
#   tests/mutate.sh --timeout 300 tests/binary/mutants.tsv -- bash -c 'mkdir -p build && flock /tmp/sloppy-build.lock odin build src -out:build/sloppy -debug && kit/build.sh && SLOPPY_BINARY_FLAVOURS=--sanitize tests/binary/test.sh'
set -u
guard_seconds=600
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
work=$PWD/build/binary
rm -rf "$work"
mkdir -p "$work"
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$PWD/build/xdg}
export SLOPPY_CHECK_LEAKS=1
test_area="binary"
quiet() { ! grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked ' "$1"; }

for flavour in ${SLOPPY_BINARY_FLAVOURS:---sanitize --release}; do
    for name in binary binary_reads radix; do
        program=$work/$name${flavour}
        if ! build/sloppy build "$flavour" -o "$program" "tests/run/$name.slop" >"$work/build.log" 2>&1; then
            fail "$flavour: tests/run/$name.slop doesn't build: $(head -5 "$work/build.log")"
            continue
        fi
        "$program" >"$work/out" 2>"$work/err"
        code=$?
        sed -n 's|^// expect: \{0,1\}||p' "tests/run/$name.slop" >"$work/want"
        if [ "$code" -eq 0 ] && cmp -s "$work/want" "$work/out" && quiet "$work/err"; then
            pass "$flavour: tests/run/$name.slop says what it should"
        else
            fail "$flavour: tests/run/$name.slop, with exit code $code: $(diff "$work/want" "$work/out" | head -6) $(grep -v 'panic:' "$work/err" | head -6)"
        fi
    done
done

if ! command -v python3 >/dev/null; then
    skip "Python's answers: there's no python3 here"
    finish_tests
fi
python3 -I tests/binary/cross.py make "${SLOPPY_BINARY_CROSS:-20000}" "${SLOPPY_BINARY_SEED:-$RANDOM}" >"$work/questions"
python3 -I tests/binary/cross.py answer "$work/questions" >"$work/theirs"
for flavour in ${SLOPPY_BINARY_FLAVOURS:---sanitize --release}; do
    tool=$work/cross$flavour
    build/sloppy build "$flavour" -o "$tool" tests/binary/cross.slop || exit 1
    "$tool" "$work/questions" >"$work/ours" 2>"$work/err"
    code=$?
    if [ "$code" -eq 0 ] && cmp -s "$work/theirs" "$work/ours" && quiet "$work/err"; then
        pass "$flavour: $(wc -l <"$work/questions") questions about bases and floats, answered as Python does"
    else
        fail "$flavour: Python's answers, with exit code $code: $(diff "$work/theirs" "$work/ours" | head -6) $(head -3 "$work/err")"
    fi
done

carried build/sloppy tests/image/plain.slop "$work/plain.carries"
check "a program that doesn't import it has none of it" [ -s "$work/plain.carries" ] && check "not even a name" sh -c "! grep -q 'sl_binary\|varint' '$work/plain.carries'"
finish_tests
