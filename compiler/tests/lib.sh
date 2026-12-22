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
#     built_test_program SLOPPY BACKEND FILE DIR [FLAG...]   where the test program for FILE is, built: see below
#     carried SLOPPY FILE OUT [FLAG...]   the names and text a release build of FILE carries, in OUT: see below
#     carried_by_tests SLOPPY FILE OUT    the names FILE's test program has, in OUT, in the same form
#     has_c_path                 whether there's a C path, for the part of a script that's marked as going with it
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

# goes with the C path: whether there is one. What it guards is marked the same way.
has_c_path() { [ "${SLOPPY_NO_C:-}" != 1 ]; }

# The test program `SLOPPY test` builds for FILE, with `--backend BACKEND` unless that's `default`, built and run in a cache of its own in DIR,
# which is where it's found: `NAME` on the C path and `NAME-tests` on a strict one. Prints its path, or nothing if there's none. What its run said
# and how it ended aren't kept: this is for what the program is made of, which `nm` says the same way whichever backend wrote it.
built_test_program() { # SLOPPY BACKEND FILE DIR [FLAG...]
    local name sloppy=$1 file=$3 dir=$4
    name=$(basename "$3" .slop)
    [ "$2" = default ] || set -- "$@" --backend "$2"
    shift 4
    XDG_CACHE_HOME="$dir" "$sloppy" test "$@" "$file" >/dev/null 2>&1
    find "$dir" -path "*/programs/$name-*" -type f -executable \( -name "$name" -o -name "$name-tests" \) | head -1
}

# What a program carries, for a test that something is left out of it, or is in it. Written to OUT, a line each: `sym NAME` for each symbol
# `nm` lists, as the runtime's C and the libraries name them (`sym sl_fetch_begin`, `sym ZSTD_compress2`); `fn NAME` for each function of the
# program's own that its debug information has, as Sloppy writes it (`fn App.listen`, `fn glob`); and `text TEXT` for each piece of text in
# its read-only data, as a message or a header it can write, other than where its own lines are (`FILE:LINE`, as a panic says it). Built
# with `--release -g`, and the FLAGs if any: a release build leaves out what nothing reaches, and -g keeps the names. A function of the
# runtime's that a release build takes into the program's own can be gone by name, so a check that something is there looks for a `fn` or
# a `text`. The program is OUT.program. If it doesn't build, OUT is empty and this fails, with what the compiler said in OUT.err, so a
# check that a name isn't there should look that OUT isn't empty first.
carried() { # SLOPPY FILE OUT [FLAG...]
    local sloppy=$1 file=$2 out=$3
    shift 3
    rm -f "$out" "$out.program" "$out.rodata"
    "$sloppy" build --release -g "$@" -o "$out.program" "$file" >"$out.err" 2>&1 || { : >"$out"; return 1; }
    {
        names_in "$out.program"
        objcopy -O binary --only-section=.rodata "$out.program" "$out.rodata" && strings -a -n 3 "$out.rodata" | grep -vF "$file:" | sed 's/^/text /'
    } >"$out.tmp" 2>/dev/null
    mv "$out.tmp" "$out"
    [ -s "$out" ]
}

# A program's `sym` and `fn` lines, as `carried` has them.
names_in() { # the program
    nm "$1" | awk 'NF > 1 { print "sym " $NF }'
    readelf --debug-dump=info "$1" | awk '/DW_TAG_/ { named = /DW_TAG_subprogram/ } named && /DW_AT_name/ { sub(/^.*DW_AT_name *: (\([^)]*\) *)*(: )?/, ""); print "fn " $0 }'
}

# The same lines for the test program `SLOPPY test -g` builds of FILE. It's a debug build, with the whole of the runtime's objects, so it's the `fn`
# lines, of the program's functions and the libraries' it reaches, and the calls it makes (`sym lab_call_fn_NAME`), that say what was written for it.
carried_by_tests() { # SLOPPY FILE OUT
    local program
    rm -rf "$3" "$3.cache"
    program=$(built_test_program "$1" default "$2" "$3.cache" -g)
    : >"$3"
    [ -n "$program" ] && names_in "$program" >"$3" 2>/dev/null
    rm -rf "$3.cache"
    [ -s "$3" ]
}

# FILE is a `sloppy test` program whose fixtures start what this script needs, and whose test runs the script again with `bash -c "$SLOPPY_RERUN"`, saying in its environment where it all is.
# That second time SLOPPY_UNDER_FIXTURE is set. What the fixtures started is gone when the run is, however it ends. A skip fails, as these say for themselves if they can't run. This doesn't return.
run_under_fixture() {
    local sloppy=$1 file=$2
    shift 2
    SLOPPY_RERUN="unset SLOPPY_TEST_BROKER SLOPPY_RERUN; SLOPPY_UNDER_FIXTURE=1 exec $(printf '%q ' bash "$SLOPPY_GUARDED" "$@")" "$sloppy" test --no-skips --timeout 0 "$file"
    exit
}
