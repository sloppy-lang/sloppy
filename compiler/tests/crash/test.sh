#!/usr/bin/env bash
# What a program says when it dies, as that's all there is to go on with nobody watching. Nothing here may be silent, and the exit code stays what it would have been.
set -u
guard_seconds=200
. "$(dirname "$0")/../guard.sh"
test_area=crash
compiler=$(cd "$(dirname "$0")/../.." && pwd)
sloppy=$compiler/build/sloppy
here=$compiler/tests/crash
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
ulimit -S -c 0 # the soft limit, so one check below can say a stack overflow leaves no core dump where one would be allowed

"$sloppy" build -o "$work/debug" "$here/crash.slop" || exit 1
"$sloppy" build --release -o "$work/stripped" "$here/crash.slop" || exit 1
"$sloppy" build --release -g -o "$work/symbols" "$here/crash.slop" || exit 1

dies() { # what to call it, which build, which way, the exit code it has to have, then what it has to say
    local what=$1 binary=$2 way=$3 code=$4 wanted=$5 got
    got=$( (ulimit -v 1500000; "$work/$binary" "$way" 2>&1 >/dev/null); echo "exit=$?")
    is "$what, by its exit code" "exit=$code" "$(printf '%s\n' "$got" | tail -1)"
    check "$what, in what it says" bash -c 'grep -q -- "$1" <<<"$2"' _ "$wanted" "$got"
}

# The runtime's own state, put wrong by `broken.c`: it stops where that's first seen, and says which check in rt/ that was: the file, the line and what should have
# been true. That line has to have the check, in the only file there of that name.
stops_at() { # what to call it, which build, which way, the file, then what should have been true
    local what=$1 binary=$2 way=$3 file=$4 condition=$5 line
    dies "$what" "$binary" "$way" 101 "^sloppy: the runtime's own state is wrong, which is a bug in it or in C it was linked with, at $file:[0-9]*: $condition\$"
    line=$("$work/$binary" "$way" 2>&1 >/dev/null | sed -n "s/.* at $file:\([0-9]*\): .*/\1/p")
    check "$what, and the check is on the line it names" bash -c '[ $# = 3 ] && sed -n "${1:?}p" "$3" | grep -qF -- "invariant($2)"' _ "$line" "$condition" "$compiler"/rt/*/"$file"
}

for build in debug stripped; do
    dies "$build, stack overflow" "$build" stack 139 "stack overflow: too much recursion"
    # The recursion is the program's own, and nothing sets where it is, as that would cost every call. So it doesn't blame a built-in, and leaves no core dump.
    got=$("$work/$build" stack 2>&1 >/dev/null)
    check "$build, a stack overflow doesn't blame a built-in function" bash -c '! grep -q "a built-in function" <<<"$1"' _ "$got"
    check "$build, nor leave a core dump" python3 -c 'import os, subprocess, sys
import resource
hard = resource.getrlimit(resource.RLIMIT_CORE)[1]
p = subprocess.Popen([sys.argv[1], "stack"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, preexec_fn=lambda: resource.setrlimit(resource.RLIMIT_CORE, (hard, hard)))
_, status = os.waitpid(p.pid, 0)
sys.exit(1 if os.WCOREDUMP(status) or not os.WIFSIGNALED(status) else 0)' "$work/$build"
    dies "$build, out of memory" "$build" memory 134 "ran out of memory"
    dies "$build, abort" "$build" abort 134 "the program stopped"
    dies "$build, a task's stack" "$build" task-stack 101 "stack overflow in a task"
    dies "$build, a panic still says where" "$build" index 101 "crash.slop:19: panic: index 5"
    dies "$build, a rule broken by subtracting" "$build" rule 101 "crash.slop:[0-9]*: panic: this isn't a valid \`Stock\`, which has to satisfy \`self > 0\`"
    stops_at "$build, a channel that counts more than it holds" "$build" channel channels.odin "u64(c.count) < u64(c.capacity)"
    stops_at "$build, a scope whose count and list disagree" "$build" scope scopes.odin "s.active == 0 && s.first == nil && s.remotes == nil"
    stops_at "$build, a wait on a descriptor that's a failed call's answer" "$build" descriptor descriptors.odin "fd >= 0"
    stops_at "$build, a retain of what's already freed" "$build" freed memory.odin "block.next == nil || (uintptr(block.next) | uintptr(block.next.next)) & 15 == 0"
    stops_at "$build, a string with a negative length" "$build" length strings.odin "len >= 0"
done

# A top-level `let` is worked out before `main`, and a panic there says which, with and without tasks.
"$sloppy" build -o "$work/starting" "$here/starting.slop" || exit 1
for build in debug stripped starting; do
    got=$( (CRASH_AT_START=x "$work/$build" start 2>&1 >/dev/null); echo "exit=$?")
    is "$build, a panic before main, by its exit code" "exit=101" "$(printf '%s\n' "$got" | tail -1)"
    check "$build, a panic before main says where and which let" bash -c 'grep -q -- "panic: CRASH_AT_START to be a number" <<<"$1" && grep -q -- "^while starting \`[A-Z]*\`, before \`main\`$" <<<"$1"' _ "$got"
    is "$build, and without one it starts" "1" "$("$work/$build" start 2>/dev/null)"
done

trace() { SLOPPY_BACKTRACE=1 "$work/$1" "$2" 2>&1 >/dev/null; }
if command -v addr2line >/dev/null && ldd "$work/symbols" >/dev/null 2>&1 && ldd "$work/symbols" | grep -q libc.so; then
    check "a release build with symbols has some of it, as what's inlined can't always be told apart" bash -c 'grep -q "^  in serve$" <<<"$1"' _ "$(trace symbols index)"
    for build in debug; do
        for name in total handle serve; do
            check "$build: a backtrace has $name" bash -c 'grep -q "^  in $1\$" <<<"$2"' _ "$name" "$(trace "$build" index)"
        done
        check "$build: and from a task" bash -c 'grep -q "^  in handle$" <<<"$1"' _ "$(trace "$build" task)"
        check "$build: and from inside a closure" bash -c 'grep -q "^  in a closure in main$" <<<"$1"' _ "$(trace "$build" closure)"
    done
else
    skip "backtraces: they need glibc and addr2line"
fi

is "without being asked for, there's no backtrace" "" "$("$work/debug" index 2>&1 >/dev/null | grep '^  in ')"
is "a stripped build has none to give" "" "$(trace stripped index | grep '^  in ')"

# The compiler itself, on a package big enough that its files are read on several threads (`parse_parts`), with a mistake in each: a mistake
# found on one of those threads is said as on the main thread, where it once read state only the main thread had and crashed.
mkdir -p "$work/big"
printf 'fn main() {\n  print("${p0n1(1)}")\n}\n' >"$work/big/main.slop"
for part in 0 1 2 3; do
    awk -v part=$part 'BEGIN { for (i = 0; i < 2600; i++) print (i == 1300 ? "fn broken" part "( {" : "fn p" part "n" i "(x: int): int { return x + " i " }") }' >"$work/big/part$part.slop"
done
got=$("$sloppy" check "$work/big" 2>&1; echo "exit=$?")
is "a mistake in a big package read on several threads, by the compiler's exit code" "exit=1" "$(printf '%s\n' "$got" | tail -1)"
check "and it says each" bash -c 'for part in 0 1 2 3; do grep -q "part$part.slop:1301:[0-9]*: error: a \`}\` is probably missing" <<<"$1" || exit 1; done' _ "$got"
finish_tests
