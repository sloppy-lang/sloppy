#!/usr/bin/env bash
# What test.sh leaves out, as its programs are what they were when it last passed, and what it runs again, as it failed beside the rest. Both are seen in a small
# repository of repo/'s own, which has the real test.sh, unchanged.sh and compiler, with repo/steps.sh for what they'd build and run: a few steps that take no
# time, and fail as often as they're told to.
#
# mutants.tsv is a list of bugs this has to notice:
#
#   tests/mutate.sh --timeout 300 tests/unchanged/mutants.tsv -- bash -c 'mkdir -p build && sql/deps.sh && odin build src -out:build/sloppy -debug && kit/build.sh && tests/unchanged/test.sh'
set -u
guard_seconds=600
. "$(dirname "$0")/../guard.sh"
test_area=unchanged
cd "$(dirname "$0")/../.." || exit 1
command -v git >/dev/null || skip_all "there's no git to say what a step's files are, and so nothing is left out"
here=$PWD/tests/unchanged
work=$PWD/build/unchanged
cache=$PWD/build/unchanged.cache # not where the checkouts are, as the directory they're in is covered for one that's gone
rm -rf "${work:?}" "${cache:?}"
mkdir -p "$work"

checkout() { # its name: a copy of that repository, as another clone of it would be
	local to=$work/$1/compiler
	mkdir -p "$to/build/fails" "$to/sql"
	cp -r "$here/repo/." "$to"
	mv "$to/examples" "$work/$1"
	cp tests/guard.sh tests/lib.sh tests/unchanged.sh "$to/tests"
	cp src/main.odin src/processes.odin src/test_broker.odin src/test_options.odin src/build_limits.odin src/backend_kit_make.odin "$to/src"
	sed 's|^mkdir -p build/steps$|. ./steps.sh\n&|' test.sh >"$to/test.sh"
	printf '#!/bin/sh\n' >"$to/sql/deps.sh"
	chmod +x "$to/test.sh" "$to/sql/deps.sh"
	ln build/sloppy "$to/build/sloppy"
	ln -s "$PWD/build/kit" "$to/build/kit"
	mv "$to/build_tests.sh" "$to/build/tests"
	printf 'build/\n' >"$to/.gitignore"
	GIT_CONFIG_GLOBAL=/dev/null git -C "$work/$1" init -q
}
fails() { # in which checkout, then how many more times each step or compiler test fails, as `name=2`. The rest pass.
	local in=${1:?} one
	rm -f "${work:?}/${in:?}/compiler/build/fails/"*
	for one in "${@:2}"; do echo "${one#*=}" >"$work/$in/compiler/build/fails/${one%%=*}"; done
}
run() { # in which checkout, then test.sh's arguments. What it says is in $work/said.
	(cd "$work/$1/compiler" && SLOPPY_TEST_CAPPED=1 SLOPPY_TEST_TURN=1 SLOPPY_TEST_CACHE=$cache GITHUB_ACTIONS=${on_github:-} ./test.sh "${@:2}") >"$work/said" 2>&1
}
says() { grep -qF -- "$1" "$work/said"; }
silent() { ! says "$1"; }
left_out() { # in which checkout, then which of its steps, or `thing`: whether it would be, asked without a run
	(
		cd "$work/$1/compiler" || exit 2
		export SLOPPY_TEST_CACHE=$cache
		all=${all:-false} alone=${alone:-false}
		. tests/unchanged.sh
		UNCHANGED="|${2:-thing}|"
		unchanged "${2:-thing}" "tests/${2:-thing}/test.sh"
	)
}
runs() { ! left_out "$@"; }
changed() { # a file in the checkout `one`, what to change in it and to what, and then which step, or `thing`: whether it would run then. It's put back.
	local file=$work/one/compiler/$1 code=1
	cp "$file" "$work/was"
	sed -i "s|$2|$3|" "$file"
	if cmp -s "$file" "$work/was"; then
		echo "$1 has no $2"
	elif runs one "${4:-thing}"; then
		code=0
	fi
	cp "$work/was" "$file"
	return "$code"
}

checkout one
fails one once=1 always=9 b=1
A_SECRET=hunter2-$$ run one
is "a run with a step that always fails fails" 1 "$?"
check "which is the one it lists" grep -qx 'FAILED: always' "$work/said"
check "after running it again" test "$(grep -c '^FAIL always, in ' "$work/said")" = 2
check "a step that failed once passes alone, and so does a compiler test" says "Failed beside the other steps, and passed alone: compiler (b), once. What each said the first time is in build/steps/NAME.first.log."
check "what it said the first time is kept" grep -q 'once failed' "$work/one/compiler/build/steps/once.first.log"
is "only that one of the compiler's tests ran again" "-tests:sloppy.b" "$(tail -1 "$work/one/compiler/build/asked")"
report=$work/one/compiler/build/test-results/junit.xml
check "the report has the compiler's tests that passed the first time too" test "$(grep -cE 'name="(a|b|c)"' "$report")" = 3
check "and says what passed alone" grep -q 'failed beside the other steps, and passed alone' "$report"
check "what could be left out ran" says "ok   thing, in "
check "and nothing was" silent "Left out"
check "what's kept of that is without what was in the environment" test -z "$(grep -rl "hunter2-$$" "$cache" "$work/one/compiler/build")"
check "but for what the step's script set" grep -rqa '^FORCE_COLOR=1$' "$cache/passed/thing"

fails one
run one
is "a run with nothing wrong passes" 0 "$?"
check "and leaves out the step whose programs are what they were" grep -q "^SKIP thing: it passed at ..:.. on .* in $work/one, with the same programs\$" "$work/said"
check "and one that left a check out itself, as it would again" says "SKIP partly: it passed at "
check "which it says at the end" says "Left out, as their programs are what they were when they last passed: 2 of those, each with a SKIP above. --all runs them too."
check "the report says so too" grep -q "it passed at .* with the same programs" "$report"
check "a step that isn't one of those ran" says "ok   once, in "
check "and so did one that asked the compiler for what isn't a program" says "ok   formats, in "

checkout two
if unshare --user --map-current-user --keep-caps --mount mount -t tmpfs tmpfs "$work" 2>/dev/null; then
	check "a pass in one checkout counts in another, whose programs and messages have its own folder in them" left_out two
	mv "$work/one" "$work/gone"
	check "and still does once the first is gone" left_out two
	check "which leaves nothing where that was" test ! -e "$work/one"
	mv "$work/gone" "$work/one"
else
	skip "a pass in one checkout counts in another: this can't mount anything here"
fi
mkdir -p "$work/none"
printf '#!/bin/sh\nexit 1\n' >"$work/none/unshare"
chmod +x "$work/none/unshare"
PATH=$work/none:$PATH check "where nothing can be mounted, it only counts in its own" runs two
PATH=$work/none:$PATH check "where it does" left_out one
all=true check "--all runs it" runs one
alone=true check "and so does a run it failed in, whatever passed elsewhere" runs one
check "a change to a program runs it" changed tests/thing/says.slop hello goodbye
check "a change to what it compares with runs it" changed tests/thing/says.expect hello goodbye
check "with nothing from the compiler that differs" test ! -e "$work/one/compiler/build/seen/thing.differs"
check "a change to its script runs it" changed tests/thing/test.sh 'cannot be' 'is not'
check "a change to another step's file that it uses runs it" changed tests/counted/shared.txt shared other
check "a change to any file of a directory it reads runs it" changed lib/two.slop two three
check "a change to what an example's script uses runs it, where its script runs that" changed ../examples/hello/tests/said.txt hello goodbye
check "a change to what makes a kit runs it, where its script uses something of one" changed kit/build.sh another 'some other' partly
check "and one to what it could be made from" changed parts/one.txt part piece partly
check "and one to how the compiler makes it" changed src/backend_kit_make.odin 'package sloppy' 'package  sloppy' partly
echo '// more' >>"$work/one/compiler/src/names_test.odin"
check "and not one to the rest of the compiler's source" left_out one partly
mv "$work/one/compiler/tests/counted/shared.txt" "$work/one/compiler/build/shared.txt"
ln -s ../../build/shared.txt "$work/one/compiler/tests/counted/shared.txt"
check "a link in place of a file it uses runs it, with the same in it" runs one
mv "$work/one/compiler/build/shared.txt" "$work/one/compiler/tests/counted/shared.txt"
chmod -x "$work/one/compiler/tests/counted/test.sh"
check "a script it runs that can't be run any more runs it" runs one
chmod +x "$work/one/compiler/tests/counted/test.sh"
check "a change to how the compiler runs a program runs it" changed src/processes.odin 'package sloppy' 'package  sloppy'
THING_NUMBER=7 check "a setting its script takes runs it" runs one
mkdir -p "$work/bin"
printf '#!/bin/sh\n' >"$work/bin/second-opinion"
chmod +x "$work/bin/second-opinion"
PATH=$work/bin:$PATH check "a tool its script looked for runs it once it's here" runs one partly
check "and not before" left_out one partly
check "put back, it's left out" left_out one
mv "$work/one/.git" "$work/one/git"
export GIT_CEILING_DIRECTORIES=$work
run one
check "with no git to say what its files are, it runs" says "ok   thing, in "
check "and isn't left out next time" runs one
unset GIT_CEILING_DIRECTORIES
mv "$work/one/git" "$work/one/.git"

# The same is asked of the compiler without looking at the step's files first, which it was those that changed above.
kept=$(ls -d "$cache"/passed/thing/*/*/)
kept=${kept%/}
same_answers() { (cd "$work/one/compiler" && mkdir -p build/again && build/sloppy __again 2 build/again "$kept") >"$work/said" 2>&1; }
other_answers() { ! same_answers; }
check "the compiler answers the same" same_answers
for change in s/hello/jello/ s/word/term/; do
	sed -i "$change" "$work/one/compiler/tests/thing/says.slop"
	check "a program with as many letters, but for $change, is another" other_answers
	check "which is said" says "tests/thing/says.slop\` builds another program"
	cp tests/unchanged/repo/tests/thing/says.slop "$work/one/compiler/tests/thing/says.slop"
done
check "put back, it's the same" same_answers
# What LLVM writes for a function is kept for every program that has it, with the name of the file it was first in.
mkdir -p "$work/one/compiler/build/first"
cp tests/unchanged/repo/tests/thing/says.slop "$work/one/compiler/build/first/other.slop"
(cd "$work/one/compiler" && XDG_CACHE_HOME=$work/fresh build/sloppy build --release -g -o build/first/other build/first/other.slop) || fail "other.slop doesn't build"
XDG_CACHE_HOME=$work/fresh check "and with what another program with the same functions left in the cache" same_answers

# It can't be made to say another thing here, so what it's compared with is.
answered() { # what to change in the kept answers, for `sed`: whether `thing` would run then
	local code=1
	cp -r "$kept" "$work/answers"
	sed -i "$1" "$kept"/[0-9]*
	if diff -rq "$kept" "$work/answers" >/dev/null; then echo "that changes no answer: $1"; elif runs one; then code=0; fi
	rm -rf "${kept:?}"
	mv "$work/answers" "$kept"
	return "$code"
}
check "another message from the compiler runs it" answered 's/nothing called/nothing CALLED/'
check "which is said" grep -qF 'says something else' "$work/one/compiler/build/seen/thing.differs"
check "another program from it runs it" answered '/^built 64$/{n;y/0123456789abcdef/123456789abcdef0/}'
check "another exit code from it runs it" answered '/^left 1$/{n;s/1/0/}'
check "which is said too" grep -qF 'ends with another exit code' "$work/one/compiler/build/seen/thing.differs"
check "put back, it's left out again" left_out one
touch -d '3 days ago' "$kept"
(
	export SLOPPY_TEST_CACHE=$cache
	. tests/unchanged.sh
	prune_passes
)
check "a pass from three days ago doesn't count" runs one

fails one once=1 thing=1 always=1 more=1 formats=1 b=1
on_github=true run one
is "a run with six failures fails" 1 "$?"
check "and runs none again" silent "once more"
check "what failed isn't left out next time" runs one
fails one all=1
run one --lanes compiler
is "a run where each of the compiler's tests fails fails" 1 "$?"
check "and runs none again" silent "once more"
fails one once=1
on_github=true run one
is "one where a step fails only beside the rest passes on GitHub too" 0 "$?"
check "which warns of it there" grep -q '^::warning::Failed beside the other steps, and passed alone: once$' "$work/said"

fails one first=1
run one
is "one where a step fails that somehow doesn't run again fails" 1 "$?"
check "and lists it" grep -qx 'FAILED: first' "$work/said"

# The names it goes by are ones there are.
. tests/unchanged.sh
steps=$(./test.sh --which | cut -f1)
unknown=$(tr '|' '\n' <<<"$UNCHANGED" | grep . | grep -vxF "$steps")
is "each step that can be left out is a step" "" "$unknown"
unknown=$(grep -oE '\bsrc/[a-z_]+\.odin' tests/unchanged.sh | while read -r file; do [ -e "$file" ] || echo "$file"; done)
is "and each of the compiler's files that count is there" "" "$unknown"
finish_tests
