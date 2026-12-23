#!/usr/bin/env bash
# What a run of test.sh shares with others on the machine: they take turns, but for --quick, and have a cache of their own. The runs here ask for a lane that isn't one,
# which test.sh refuses once it has its turn, so nothing's built or run.
set -u
guard_seconds=60
. "$(dirname "$0")/../guard.sh"
test_area=turns
cd "$(dirname "$0")/../.." || exit 1
command -v flock >/dev/null || skip_all "there's no flock, and so no turns"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/cache/zig" "$work/cache/sloppy/strict-objects"
shared=$work/cache/sloppy-tests

run() { # what it prints goes to a file by this name, then its arguments
	env -u SLOPPY_TEST_TURN -u SLOPPY_TEST_CACHE XDG_CACHE_HOME="$work/cache" ./test.sh "${@:2}" --lanes nope >"$work/$1" 2>&1
}
says_within_10s() { # a file, then what it has to say
	local tries=0
	until grep -qF -- "$2" "$1" 2>/dev/null; do
		tries=$((tries + 1))
		[ "$tries" -lt 100 ] || return 1
		sleep 0.1
	done
}

run alone
is "with nothing else running, it goes on to its arguments" 2 "$?"
check "and says what's wrong with them" grep -q 'names `nope`' "$work/alone"
check "its cache is its own" test -d "$shared/sloppy" -a ! -e "$shared/sloppy/strict-objects"
is "with no way to yours" "" "$(find "$shared" -type l -name 'sloppy*')"
is "and what else is in yours is there" "$work/cache/zig" "$(readlink "$shared/zig")"
check "the turn says who had it" grep -qF "$PWD, which started at " "$shared/turn"

# Another run, as far as anything here can tell, until it's killed.
echo "/another/checkout, which started at 12:34" >"$shared/turn"
(
	exec 8>>"$shared/turn"
	flock 8
	echo has it >"$work/holds"
	exec sleep 50
) &
holder=$!
check "another run has the turn" says_within_10s "$work/holds" "has it"
run second &
second=$!
check "a run beside it says which it waits for" says_within_10s "$work/second" "waiting for the run in /another/checkout, which started at 12:34"
run quick --quick
is "--quick doesn't wait" 2 "$?"
check "nor say it does" sh -c "! grep -q 'waiting for' '$work/quick'"
check "the other still waits" kill -0 "$second"
kill "$holder"
wait "$holder" 2>/dev/null
wait "$second"
is "and goes on once it's its turn" 2 "$?"
check "which it has now" grep -qF "$PWD, which started at " "$shared/turn"
finish_tests
