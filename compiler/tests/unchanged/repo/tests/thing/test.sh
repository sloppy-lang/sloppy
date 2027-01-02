#!/usr/bin/env bash
# What a step does that can be left out: it builds a program that's here and one it writes, and reads what the compiler says of a mistake.
set -u
guard_seconds=300
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.." || exit 1
test_area=thing
here=$PWD/tests/thing
work=$PWD/build/thing
rm -rf "${work:?}"
mkdir -p "$work"
tests/counted/test.sh thing || fail "it was told to"
build/sloppy build --release -g -o "$work/says" tests/thing/says.slop || fail "says.slop doesn't build"
is "a program from here" "$(cat tests/thing/says.expect)" "$("$work/says")"
printf '// Written in %s\nfn main() {\n  print("%s")\n}\n' "$work" "${THING_NUMBER:-41}" >"$work/written.slop"
mkdir "$work/tmp"
is "a program from its script" "${THING_NUMBER:-41}" "$(TMPDIR=$work/tmp build/sloppy run "$work/written.slop")"
rm -r "$work/tmp"
printf 'fn main() {\n  print(missing)\n}\n' >"$work/mistake.slop"
FORCE_COLOR=1 build/sloppy check "$work/mistake.slop" >"$work/said" 2>&1
check "a message, which cannot be another" grep -q $'\e\\[.*nothing called' "$work/said"
build/sloppy check "$work/mistake.slop" 2>&1 | true # which ends before anything is said
check "another step's file" test -s tests/counted/shared.txt
is "whatever is in a directory" "// one // two" "$(cat lib/*.slop | paste -sd' ')"
is "what an example's script says" hello "$("$here/../../../examples/hello/tests/say.sh")"
finish_tests
