#!/usr/bin/env bash
# Whether a test notices a bug, by putting one in. See "Mutation checks" in CONTRIBUTING.md.
#
#     tests/mutate.sh [--timeout SECONDS] MUTANTS -- COMMAND...
#
# MUTANTS has a line for each bug, with tabs between: a name, a file from the root of the repository, the text to change and what to change it to. The text is taken
# as it is, on one line, and has to be in the file exactly once. Blank lines and lines starting with # don't count. It runs COMMAND, in the matching directory of a
# private copy of the repository, once with no bug to show that it passes, which is the control, and then once for each mutant. Nothing touches the real files.
#
# Each run is under `timeout -k` in a process group of its own, one at a time, and tests/guard.sh looks after what's around it. A mutant that hangs counts as caught, and
# says so. One that left processes behind, or that nothing noticed, or that couldn't be applied makes this fail.
set -u
guard_seconds=86400
. "$(dirname "$0")/guard.sh"

seconds=600
if [ "${1:-}" = --timeout ]; then
    seconds=$2
    shift 2
fi
if [ "$#" -lt 3 ] || [ "$2" != -- ]; then
    echo "usage: mutate.sh [--timeout SECONDS] MUTANTS -- COMMAND..." >&2
    exit 2
fi
mutants=$(realpath "$1")
shift 2

root=$(git rev-parse --show-toplevel) || exit 2
below=$(realpath --relative-to="$root" .)
# Kept between runs for what they build.
copy=$root/compiler/build/m$$
logs=$copy/mutate-logs
mkdir -p "$logs"
trap 'rm -rf "${copy:?}"' EXIT
tar -C "$root" --exclude=build --exclude=.git --exclude=.claude -cf - . | tar -C "$copy" -xf - || exit 2

ulimit -c 0
run_test() { # a name. Sets `code`, `took` and `log`, and returns whether it left nothing running.
    local from=$SECONDS
    log=$logs/${1//\//_} # a `/` in a name is no directory, and that would look like the test failing
    (cd "$copy/$below" && exec env --default-signal=INT,QUIT timeout -k 5 "$seconds" "${command[@]}") >"$log" 2>&1 </dev/null &
    local group=$!
    wait "$group"
    code=$?
    took=$((SECONDS - from))
    guard_stop_left "$group" "$1"
}

command=("$@")
if ! run_test control || [ "$code" -ne 0 ]; then
    echo "FAILED the control: with no bug in, it exits with $code, so nothing about a mutant would mean anything. The last of it:"
    tail -20 "$log"
    exit 1
fi
echo "ok control: passes with no bug in, in $took s"

caught=0
missed=0
hung=0
broken=0
while IFS=$'\t' read -r name file old new; do
    case $name in '' | '#'*) continue ;; esac
    text=$(<"$copy/$file") || {
        echo "FAILED $name: can't read $file"
        broken=$((broken + 1))
        continue
    }
    without=${text//"$old"/}
    if [ "$((${#text} - ${#without}))" -ne "${#old}" ]; then
        echo "FAILED $name: the text has to be in $file exactly once, and it's there $(((${#text} - ${#without}) / ${#old})) times"
        broken=$((broken + 1))
        continue
    fi
    # From this copy, and not the real one, so that an edit made during a run isn't in the next mutant.
    cp "$copy/$file" "$logs/.as-it-was"
    printf '%s\n' "${text/"$old"/"$new"}" >"$copy/$file"
    if ! run_test "$name"; then
        broken=$((broken + 1))
    elif [ "$code" -eq 0 ]; then
        echo "SURVIVED $name: nothing noticed, in $took s"
        missed=$((missed + 1))
    elif [ "$code" -eq 124 ] || [ "$code" -eq 137 ]; then
        echo "hung $name: stopped after $seconds s"
        hung=$((hung + 1))
    else
        echo "ok $name: caught, exit $code, in $took s: $(grep -m1 -E 'FAILED|error:' "$log" | cut -c1-120)"
        caught=$((caught + 1))
    fi
    cp "$logs/.as-it-was" "$copy/$file"
done <"$mutants"

echo "$caught caught, $hung hung, $missed survived, $broken that went wrong"
[ "$missed" -eq 0 ] && [ "$broken" -eq 0 ]
