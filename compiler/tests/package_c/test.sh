#!/usr/bin/env bash
# What a package's own C is compiled with: _GNU_SOURCE, as the program's is; what pkg-config says of any library the program links, though the package
# with the C doesn't link it; and, in a build for a debugger, no optimisation and symbols, so a debugger steps into it. And that what a build kept of a
# file's C for one of those isn't taken for the other. Also what a program has of the functions that C waits by.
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
# A debug build is native on x86-64 already, and on ARM64 there are no native releases.
if [ "$(uname -m)" = x86_64 ]; then modes+=("--backend native --release"); else modes+=("--backend native"); fi
for how in "${modes[@]}" --sanitize; do
    is "${how:-debug}: it has _GNU_SOURCE" "1 12 No such file or directory c.txt" "$(printed tests/package_c/gnu/main.slop $how)"
done

if pkg-config --exists libpq 2>/dev/null; then
    # A libpq whose headers are in a directory of their own, as they are on some systems, with one that's only there.
    printf 'Name: libpq\nDescription: PostgreSQL\nVersion: 17\nLibs: %s\nCflags: %s -I%s\n' "$(pkg-config --libs libpq)" "$(pkg-config --cflags libpq)" \
        "$PWD/tests/package_c/elsewhere/include" >"$work/pkgconfig/libpq.pc"
    for how in "${modes[@]}"; do
        is "${how:-debug}: it finds a header of a library that its package links" $'42\n08000' \
            "$(PKG_CONFIG_PATH=$work/pkgconfig printed tests/package_c/elsewhere $how)"
    done
else
    skip "a header of a library that its package links: pkg-config doesn't know libpq here"
fi

# C that waits by sloppy.h's functions. A program has the one that its C calls and no other, and the scheduler's own only if it has tasks. That's so however
# the C is linked: compiled here, as an archive made ready, or as a library that the linker finds.
waits_in() { nm "$work/program" | sed -nE 's/^.* ((__wrap_)?sl_wait_[a-z]+)$/\1/p' | sort | tr '\n' ' '; }
cp -r tests/package_c/waits "$work/waits"
linked_as() { # what the package links, then what to call that here
    sed -i "s|^link .*|link \"$1\"|" "$work/waits/nap/nap.slop"
    for how in "" --release; do
        is "$2, ${how:-debug}: C that waits holds up no other task" "2 ms: true" "$(printed "$work/waits/together" $how)"
        [ -n "$how" ] || is "$2: and the program has the scheduler's side of the one it calls" "__wrap_sl_wait_ns " "$(waits_in)"
        is "$2, ${how:-debug}: and in a program without tasks it waits there" "2 ms: true" "$(printed "$work/waits/alone" $how)"
        [ -n "$how" ] || is "$2: and the program has nothing of the scheduler's" "sl_wait_ns " "$(waits_in)"
    done
}
linked_as nap.c "a C file"
cc=$(command -v cc || command -v clang || command -v gcc)
if [ -n "$cc" ] && command -v ar >/dev/null; then
    $cc -O2 -Iruntime -c "$work/waits/nap/nap.c" -o "$work/nap.o" && ar rcs "$work/waits/nap/libnap.a" "$work/nap.o" || fail "the archive didn't build"
    linked_as libnap.a "an archive"
    if command -v pkg-config >/dev/null; then
        printf 'Name: nap\nDescription: naps\nVersion: 1\nLibs: -L%s -lnap\n' "$work/waits/nap" >"$work/pkgconfig/nap.pc"
        export PKG_CONFIG_PATH=$work/pkgconfig
        linked_as pkg:nap "a library"
        unset PKG_CONFIG_PATH
    else
        skip "a library that waits: there's no pkg-config"
    fi
else
    skip "an archive that waits: there's no C compiler or \`ar\`"
fi
printed tests/run/blocking_extern.slop >/dev/null
is "a program whose C doesn't call them has none of them" "" "$(waits_in)"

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
