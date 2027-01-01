#!/usr/bin/env bash
# What a package's own C is compiled with: _GNU_SOURCE, as the program's is; what pkg-config says of any library the program links, though the package
# with the C doesn't link it; and, in a build for a debugger, no optimisation and symbols, so a debugger steps into it. And that what a build kept of a
# file's C for one of those isn't taken for the other.
set -u
guard_seconds=300
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
work=$PWD/build/package_c
rm -rf "$work"
mkdir -p "$work/pkgconfig"
test_area="a package's C"

# What a program prints, built as asked.
printed() { # its path, then how to build it
    local path=$1
    shift
    rm -f "$work/program"
    build/sloppy build "$@" -o "$work/program" "$path" 2>"$work/err" || { head -5 "$work/err"; return; }
    "$work/program" 2>&1
}

modes=("" --release)
[ "$(uname -m)" != x86_64 ] || modes+=("--backend native --release")
for how in "${modes[@]}" --sanitize; do
    is "${how:-debug}: it has _GNU_SOURCE" "1 12 No such file or directory c.txt" "$(printed tests/package_c/gnu/main.slop $how)"
done

if pkg-config --exists libpq 2>/dev/null; then
    # A libpq whose headers are in a directory of their own, as they are on some systems, with one that's only there.
    printf 'Name: libpq\nDescription: PostgreSQL\nVersion: 17\nLibs: %s\nCflags: %s -I%s\n' "$(pkg-config --libs libpq)" "$(pkg-config --cflags libpq)" \
        "$PWD/tests/package_c/elsewhere/include" >"$work/pkgconfig/libpq.pc"
    for how in "${modes[@]}"; do
        is "${how:-debug}: it finds a header of a library the program links" $'42\n08000' \
            "$(PKG_CONFIG_PATH=$work/pkgconfig printed tests/package_c/elsewhere $how)"
    done
else
    skip "a header of a library the program links: pkg-config doesn't know libpq here"
fi

if command -v gdb >/dev/null; then
    stopped() { # where a debugger stops in it, and what it's told there
        gdb -nx -batch -ex 'break reason' -ex run -ex 'info args' "$work/program" 2>&1 | sed -nE 's,^Breakpoint 1\, (reason \(.*\)) at .*/(gnu\.c:[0-9]+)$,\1 \2,p; /^error = /p' | tr '\n' ' '
    }
    is "-g: it still runs" "1 12 No such file or directory c.txt" "$(printed tests/package_c/gnu/main.slop -g)"
    is "-g: a debugger steps into it" "reason (error=2) gnu.c:$(grep -n 'return strerror_r' tests/package_c/gnu/gnu.c | cut -d: -f1) error = 2 " "$(stopped)"
    is "the build after it is an ordinary one" "1 12 No such file or directory c.txt" "$(printed tests/package_c/gnu/main.slop)"
    is "with its C optimised, which has no arguments for a debugger to read" "" "$(stopped | grep -o 'error = .*')"
else
    skip "stepping into it: gdb isn't installed"
fi
finish_tests
