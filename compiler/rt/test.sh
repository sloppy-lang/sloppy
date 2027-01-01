#!/usr/bin/env bash
# The runtime's own tests: that rt/abi and rt/libc say what C's headers do, and what each package's tests say.
#
#   rt/test.sh [--quick] [PACKAGE...]    all of them, or these, as `rt/core`. --quick leaves out AddressSanitizer
#
# They're built for the processor that a kit's programs are built for, as some of what's tested is another thing on a newer one.
set -u
guard_seconds=600
. "$(dirname "$0")/../tests/guard.sh"
cd "$(dirname "$0")/.." || exit 1
test_area="runtime"
quick=false
if [ "${1:-}" = --quick ]; then
    quick=true
    shift
fi
packages=("$@")
if [ $# -eq 0 ]; then
    mapfile -t packages < <(printf '%s\n' rt/*/*_test.odin kit/prepare/*_test.odin | xargs -n1 dirname | sort -u)
    check "rt/abi has what runtime/sloppy.h and runtime/tasks.h tell C" rt/check.sh
    check "rt/libc has what the C library's headers say" rt/libc/check.sh
fi
work=$PWD/build/runtime_tests
rm -rf "$work"
mkdir -p "$work"
flags=(-debug "-define:ODIN_TEST_TRACK_MEMORY=false" -microarch:"$([ "$(uname -m)" = x86_64 ] && echo x86-64 || echo generic)")
case $(clang -dumpmachine) in *musl) flags+=(-define:MUSL=true) ;; esac
# With musl clang has none.
leaks=()
if ! $quick && echo 'int main(void) { return 0; }' | clang -fsanitize=address -x c - -o "$work/asan" 2>/dev/null && "$work/asan"; then
    # It looks for leaks when C's `exit` is called, and Odin's is a system call. So the linker puts this in its place, which looks first and then leaves like that
    # one: C's would close what the scheduler's threads still use.
    cat >"$work/leave.c" <<'END'
int __lsan_do_recoverable_leak_check(void);
void _exit(int);
void leave(long code) __asm__("__wrap_runtime::exit");
void leave(long code) { _exit(code != 0 ? (int)code : __lsan_do_recoverable_leak_check()); }
END
    clang -c "$work/leave.c" -o "$work/leave.o" || exit 1
    flags+=(-sanitize:address)
    leaks=("-extra-linker-flags:-Wl,--wrap=runtime::exit $work/leave.o")
fi

test_package() { # one of them
    local name=${1//\//_}
    odin test "$1" -out:"$work/$name" "${flags[@]}" "${leaks[@]}" >"$work/$name.log" 2>&1
    echo $? >"$work/$name.code"
}
# A few at once, as each takes most of its time to build.
for package in "${packages[@]}"; do
    while [ "$(jobs -rp | wc -l)" -ge 3 ]; do wait -n; done
    test_package "$package" &
done
wait
for package in "${packages[@]}"; do
    name=${package//\//_}
    said=$(grep -o '^Finished [0-9]* tests\?' "$work/$name.log")
    if [ "$(cat "$work/$name.code")" = 0 ]; then pass "$package: ${said:-no tests}"; else fail "$package: $(tail -40 "$work/$name.log")"; fi
done
finish_tests
