#!/usr/bin/env bash
# The vector code in runtime/sloppy_vector.h and lib/sl_crc32.h: tests/vector/unit.c, which runs each against its plain C, under ASan and UBSan and at -O2, then
# tests/vector/run.slop through the libraries, under the sanitizers and in --release. Then that a program that doesn't import `gzip` or `binary` has no CRC in
# it, and, where there's zig, that it all builds for ARM64 Linux and Mac, whose NEON code can only be compiled here, not run.
#
#   tests/vector/test.sh --unit    only unit.c, which is what tests/vector/mutants.tsv needs
#   tests/vector/test.sh --bench   also times tests/vector/bench.slop, which checks nothing, as the answer depends on what else is running
#
# For tests/mutate.sh, with the choice of the vector code and what it leaves to the plain C, which needs no compiler built. From compiler/:
#   tests/mutate.sh --timeout 300 tests/vector/mutants.tsv -- tests/vector/test.sh --unit
set -u
guard_seconds=900
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
test_area="vector"
work=$PWD/build/vector
rm -rf "$work"
mkdir -p "$work"
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$PWD/build/xdg}
export SLOPPY_CHECK_LEAKS=1
here=tests/vector
quiet() { ! grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked ' "$1"; }

# On musl, tests/image/musl_cc.sh is gcc with what musl's sanitizers can do, and gcc's warnings aren't clang's, so they don't stop it there.
cc=${SLOPPY_CC:-clang}
strict=-Werror
[ -n "${SLOPPY_CC:-}" ] && strict=
unit() { # what to call it, then the flags
    local what=$1
    shift
    if ! "$cc" -Wall -Wextra $strict "$@" -pthread "$here/unit.c" -o "$work/unit" >"$work/unit.build" 2>&1; then
        fail "$what: unit.c doesn't build: $(head -5 "$work/unit.build")"
        return
    fi
    nice -n 19 "$work/unit" >"$work/unit.out" 2>&1
    local code=$?
    if [ "$code" -eq 0 ] && grep -q '^all passed$' "$work/unit.out" && quiet "$work/unit.out"; then
        pass "$what: $(head -1 "$work/unit.out"), $(grep ' comparisons$' "$work/unit.out")"
    else
        fail "$what: exit code $code"
        grep -v '^ok ' "$work/unit.out" | sed 's/^/  | /' | tail -30
    fi
}
unit "the vector code against the plain C, under ASan and UBSan" -g -O1 -fsanitize=address,undefined -fno-sanitize-recover=undefined -fno-omit-frame-pointer
unit "the same at -O2" -O2
[ "${1:-}" = --unit ] && finish_tests

for flavour in --sanitize --release; do
    build/sloppy test "$flavour" "$here/run.slop" >"$work/run.out" 2>&1
    code=$?
    if [ "$code" -eq 0 ] && grep -q ', 0 failed' "$work/run.out" && quiet "$work/run.out"; then
        pass "$flavour: $(tail -1 "$work/run.out")"
    else
        fail "$flavour: tests/vector/run.slop, exit code $code"
        grep -v '^ok ' "$work/run.out" | sed 's/^/  | /' | tail -30
    fi
done

carried build/sloppy tests/image/plain.slop "$work/plain.carries"
check "a program that doesn't import gzip or binary has no CRC" [ -s "$work/plain.carries" ] && check "not even a name" sh -c "! grep -qi 'crc' '$work/plain.carries'"

. tests/target_kit.sh
builds_for() { # the target
    if XDG_CACHE_HOME=$work/cross build/sloppy build --release --target "$1" -o "$work/uses-$1" "$here/uses.slop" >"$work/cross.out" 2>&1; then
        pass "it builds for $1"
    else
        fail "it doesn't build for $1: $(head -8 "$work/cross.out")"
    fi
}
if target_kit aarch64-linux-musl; then builds_for aarch64-linux-musl; else no_target_kit "building for ARM64"; fi
# goes with the C path: a Mac, whose NEON code is the same file's. The kit has no runtime for one.
if has_c_path; then
    if command -v zig >/dev/null; then builds_for aarch64-macos; else skip "building for a Mac: there's no zig to build with"; fi
fi

if [ "${1:-}" = --bench ]; then
    build/sloppy test --bench "$here/bench.slop"
fi
finish_tests
