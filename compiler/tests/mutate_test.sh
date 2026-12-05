#!/usr/bin/env bash
# What says whether a test notices a bug has to be able to say that it didn't. On a repository of its own, so that nothing real is ever being edited.
set -u
guard_seconds=120
. "$(dirname "$0")/guard.sh"
ulimit -c 0
tool=$(cd "$(dirname "$0")" && pwd)
work=$tool/../build/mutate_test
rm -rf "$work"
mkdir -p "$work/repo/compiler/tests"
cp "$tool/mutate.sh" "$tool/guard.sh" "$work/repo/compiler/tests/"
cd "$work/repo" || exit 1
git init -q .
printf 'one\n' >target.txt

failures=0
says() { # what, what the output has to have in it, the output
    if printf '%s' "$3" | grep -qF -- "$2"; then
        echo "ok mutate.sh: $1"
    else
        echo "FAILED mutate.sh: $1: nothing says \`$2\` in:"
        printf '%s\n' "$3" | sed 's/^/  | /'
        failures=$((failures + 1))
    fi
}
run() { # what it should exit with, then a mutant's lines, then the command
    local want=$1 lines=$2 got
    shift 2
    printf "$lines" >"$work/mutants.tsv"
    # With a mark of its own, as it stops whatever has one when a run ends, and this is what it might have started.
    out=$(env -u SLOPPY_TEST_MARK compiler/tests/mutate.sh --timeout 30 "$work/mutants.tsv" -- "$@" 2>&1)
    got=$?
    if [ "$got" -ne "$want" ]; then
        echo "FAILED mutate.sh: it exits with $got, and should with $want:"
        printf '%s\n' "$out" | sed 's/^/  | /'
        failures=$((failures + 1))
    fi
}

# A test that notices a bug, and one that doesn't, with a `/` in each of their names. That used to be somewhere to log to that wasn't there, so nothing ran, and it looked as if a test had failed.
run 0 'caught/here\ttarget.txt\tone\ttwo\n' grep -q one target.txt
says "a mutant with a \`/\` in its name can be caught" "ok caught/here: caught, exit 1" "$out"
run 1 'not/caught/here\ttarget.txt\tone\ttwo\n' true
says "and can get through" "SURVIVED not/caught/here" "$out"
says "and that's counted" "0 caught, 0 hung, 1 survived" "$out"
run 1 'no-slash\ttarget.txt\tone\ttwo\n' true
says "without one, the same" "SURVIVED no-slash" "$out"

# Each mutant starts from what was copied, whatever's happened to the real file since. The first edit here used to be in what the second mutant was looking for its text in.
run 0 'first\ttarget.txt\tone\ttwo\nsecond\ttarget.txt\tone\tthree\n' sh -c "echo edited >'$work/repo/target.txt'; grep -q one target.txt"
says "an edit during a run doesn't reach the next mutant" "2 caught, 0 hung, 0 survived, 0 that went wrong" "$out"

printf 'one\n' >target.txt
run 1 'gone\ttarget.txt\tnot there\tx\n' true
says "what can't be applied is an error" "FAILED gone" "$out"

[ "$failures" -eq 0 ]
