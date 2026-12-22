#!/usr/bin/env bash
# `import std/system`, `fs.createTempFile`, `fs.createTempDir` and atomic writes: the tests in tests/system/system.slop under ASan and UBSan with leak checking, and then with
# --release, whose free lists ASan bypasses, then once more with no `$HOME` or `$TMPDIR`. `TMPDIR` points into build/system, and nothing is made anywhere else.
set -u
guard_seconds=300
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
compiler=$PWD
work=$PWD/build/system
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$PWD/build/xdg}
export SLOPPY_CHECK_LEAKS=1

test_area="system"

case "$(uname -s)" in Darwin) os=Mac ;; *) os=Linux ;; esac
case "$(uname -m)" in arm64 | aarch64) arch=Arm64 ;; *) arch=X64 ;; esac
export SYSTEM_TEST_OS=$os SYSTEM_TEST_ARCH=$arch SYSTEM_TEST_HOST=$(uname -n) SYSTEM_TEST_NPROC=$(nproc 2>/dev/null || sysctl -n hw.ncpu)
export SYSTEM_TEST_ROOT=$([ "$(id -u)" = 0 ] && echo 1 || echo 0)
export SYSTEM_TEST_DIR=$work/tree SYSTEM_TEST_TMP=$work/tmp

fresh() {
    chmod -R u+rwx "$work" 2>/dev/null
    rm -rf "$work"
    mkdir -p "$work/tree/linked" "$work/tmp"
    echo before >"$work/tree/linked/real"
    ln -s real "$work/tree/linked/link"
    SYSTEM_TEST_CWD=$(cd "$work/tree" && pwd -P)
    export SYSTEM_TEST_CWD
}

# The tests run in $work/tree, so the build's paths are absolute.
run() {
    local label=$1
    shift
    fresh
    (cd "$work/tree" && "$@" "$compiler/build/sloppy" test "$flags" "$compiler/tests/system/system.slop") >"$work.out" 2>&1
    code=$?
    if [ "$code" -eq 0 ] && grep -q ', 0 failed' "$work.out" && ! grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked ' "$work.out"; then
        pass "$label: $(tail -1 "$work.out")"
    else
        fail "$label: exit code $code"
        grep -v '^ok ' "$work.out" | cut -c1-400 | sed 's/^/  | /' | head -40
    fi
}

for flags in --sanitize --release; do
    run "${flags#--}" env TMPDIR="$work/tmp/"
done
# The user database's home, if it has one for this user, and /tmp when there's no `$TMPDIR`: nothing is made there, and the C compiler goes by `$TMP`.
passwd_home=$(awk -F: -v uid="$(id -u)" '$3 == uid { print $6; exit }' /etc/passwd)
flags=--release
run "no HOME or TMPDIR" env -u HOME -u TMPDIR TMP="$work/tmp" TEMP="$work/tmp" SYSTEM_TEST_PASSWD_HOME="$passwd_home"

# `sl_cpus` isn't looked for, as a server asks it how many threads to run.
carried build/sloppy tests/image/plain.slop "$work.plain.carries"
check "a program that doesn't import it has none of it" [ -s "$work.plain.carries" ] && check "not even a name" sh -c "! grep -q 'sl_system\|sl_write_atomic\|sl_fs_temp' '$work.plain.carries'"

chmod -R u+rwx "$work" 2>/dev/null
rm -rf "$work" "$work.out" "$work.plain.c" "$work.err"
if [ "$failures" -gt 0 ]; then
    echo "FAILED tests/system"
    exit 1
fi
echo "ok tests/system"
