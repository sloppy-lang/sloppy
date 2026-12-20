# What a test script says about itself, which guard.sh brings in. Set `test_area` to have what's printed say where it's from.
#
#     pass "what"                what was checked is right
#     fail "what, and why"       it's not, and the script goes on
#     check "what" COMMAND...    pass or fail, by whether the command succeeds
#     is "what" WANTED ACTUAL    pass or fail, by whether those are the same
#     skip "what, and why"       this part couldn't be checked here, and the script goes on
#     skip_all "what, and why"   none of it can, which is exit code 77, and not a pass
#     finish_tests               exit, with 1 if anything failed
#     run_under_fixture SLOPPY FILE "$@"   for a script that's bash around something real: see below
#     built_test_program SLOPPY BACKEND FILE DIR   where the test program for FILE is, built: see below
#
# With SLOPPY_TEST_EVENTS set, as test.sh does, each of those also adds a line to that file in the form of `sloppy test --machine`, which is how one check gets into a report.
failures=0
test_area=""
# Only for this script, as what it runs can be another one, which fails on purpose to see what happens.
test_events=${SLOPPY_TEST_EVENTS:-}
unset SLOPPY_TEST_EVENTS

test_event() { # pass, fail or skip, then the name, then what to say about it
    [ -z "$test_events" ] && return 0
    local name=$2 message=${3:-}
    name=${name//\\/\\\\} name=${name//$'\t'/\\t} name=${name//$'\r'/\\r} name=${name//$'\n'/\\n}
    message=${message//\\/\\\\} message=${message//$'\t'/\\t} message=${message//$'\r'/\\r} message=${message//$'\n'/\\n}
    printf 'test\t%s\t%s\t0\t%s\n' "$1" "$name" "$message" >>"$test_events"
}

pass() {
    echo "ok ${test_area:+$test_area: }$*"
    test_event pass "$*"
}
fail() {
    echo "FAILED ${test_area:+$test_area: }$*"
    failures=$((failures + 1))
    test_event fail "${*%%$'\n'*}" "$*"
    [ -z "${PROCESSES_FAIL_FAST:-}" ] || exit 1 # for a mutation run, where that's all it needs to know
}
check() {
    local what=$1
    shift
    if "$@"; then pass "$what"; else fail "$what"; fi
}
is() {
    if [ "$2" = "$3" ]; then pass "$1"; else fail "$1: expected \`$2\`, got \`$3\`"; fi
}
skip() {
    echo "SKIPPED $*"
    test_event skip "${*%%$'\n'*}" "$*"
}
skip_all() {
    skip "$@"
    exit 77
}
finish_tests() {
    exit $((failures > 0 ? 1 : 0))
}

# The test program `SLOPPY test` builds for FILE, with `--backend BACKEND` unless that's `default`, built and run in a cache of its own in DIR,
# which is where it's found: `NAME` on the C path and `NAME-tests` on a strict one. Prints its path, or nothing if there's none. What its run said
# and how it ended aren't kept: this is for what the program is made of, which `nm` says the same way whichever backend wrote it.
built_test_program() { # SLOPPY BACKEND FILE DIR
    local name
    name=$(basename "$3" .slop)
    if [ "$2" = default ]; then XDG_CACHE_HOME="$4" "$1" test "$3"; else XDG_CACHE_HOME="$4" "$1" test --backend "$2" "$3"; fi >/dev/null 2>&1
    find "$4" -path "*/programs/$name-*" -type f -executable \( -name "$name" -o -name "$name-tests" \) | head -1
}

# FILE is a `sloppy test` program whose fixtures start what this script needs, and whose test runs the script again with `bash -c "$SLOPPY_RERUN"`, saying in its environment where it all is.
# That second time SLOPPY_UNDER_FIXTURE is set. What the fixtures started is gone when the run is, however it ends. A skip fails, as these say for themselves if they can't run. This doesn't return.
run_under_fixture() {
    local sloppy=$1 file=$2
    shift 2
    SLOPPY_RERUN="unset SLOPPY_TEST_BROKER SLOPPY_RERUN; SLOPPY_UNDER_FIXTURE=1 exec $(printf '%q ' bash "$SLOPPY_GUARDED" "$@")" "$sloppy" test --no-skips --timeout 0 "$file"
    exit
}
