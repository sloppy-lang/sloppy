#!/usr/bin/env bash
# `import std/xml`: the tests in tests/xml/xml.slop, then conform.slop on the cases in conformance.tsv and the documents in docs/, whose answers are conformance.expect, and
# on those cut, flipped and spliced. All of it under ASan and UBSan with leak checking, and then with --release, whose free lists ASan bypasses.
# SLOPPY_XML_FUZZ says how many documents to fuzz with under the sanitizers, and --release gets five times that.
#
#   tests/xml/test.sh --cross    also asks Python's `xml.etree`, which is expat, about every case and document, and fails where the two differ. It's not part
#                                of the suite, as the answer would then depend on the Python that's installed.
#   tests/xml/test.sh --speed    also times reading 30 MB, and says how fast that was. It checks nothing, as the answer depends on what else is running.
#
# For tests/mutate.sh, with what this checks. Building the compiler each time is most of what each one takes:
#   tests/mutate.sh --timeout 400 tests/xml/mutants.tsv -- bash -c 'mkdir -p build && sql/deps.sh && odin build src -out:build/sloppy -debug && kit/build.sh && SLOPPY_XML_FLAVOURS=--sanitize tests/xml/test.sh'
set -u
guard_seconds=900
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
work=$PWD/build/xml
rm -rf "$work"
mkdir -p "$work"
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$PWD/build/xdg}
export SLOPPY_CHECK_LEAKS=1

test_area="xml"
clean() { ! grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked \|panic' "$1"; }

fuzz=${SLOPPY_XML_FUZZ:-20000}
for flavour in ${SLOPPY_XML_FLAVOURS:---sanitize --release}; do
    build/sloppy test "$flavour" tests/xml/xml.slop >"$work/out" 2>&1
    code=$?
    if [ "$code" -eq 0 ] && grep -q ', 0 failed' "$work/out" && clean "$work/out"; then
        pass "$flavour: $(tail -1 "$work/out")"
    else
        fail "$flavour: exit code $code"
        grep -v '^ok ' "$work/out" | sed 's/^/  | /' | tail -40
    fi

    build/sloppy build "$flavour" -o "$work/conform" tests/xml/conform.slop || exit 1
    timeout -k 5 120 "$work/conform" cases tests/xml/conformance.tsv >"$work/said" 2>"$work/err"
    code=$?
    timeout -k 5 120 "$work/conform" dump tests/xml/docs/* >>"$work/said" 2>>"$work/err"
    code=$((code + $?))
    if [ "$code" -eq 0 ] && cmp -s "$work/said" tests/xml/conformance.expect && clean "$work/err"; then
        pass "$flavour: $(wc -l <"$work/said") cases and documents come to what they should, whole and in pieces, and are written and read back"
    else
        fail "$flavour: the cases and documents, with exit code $code"
        diff tests/xml/conformance.expect "$work/said" | head -20
        tail -20 "$work/err"
    fi
    [ "$flavour" = --release ] && fuzz=$((fuzz * 5))
    timeout -k 5 600 "$work/conform" fuzz "$fuzz" 1 tests/xml/conformance.tsv tests/xml/docs/* >"$work/fuzzed" 2>&1
    code=$?
    if [ "$code" -eq 0 ] && clean "$work/fuzzed"; then
        pass "$flavour: $(tail -1 "$work/fuzzed")"
    else
        fail "$flavour: fuzzing, with exit code $code"
        tail -30 "$work/fuzzed"
    fi
done

carried build/sloppy tests/image/plain.slop "$work/plain.carries"
check "a program that doesn't import it has none of it" [ -s "$work/plain.carries" ] && check "not even a name" sh -c "! grep -qi 'xml' '$work/plain.carries'"
# Nothing is ever read but what it's handed: the library imports nothing but `time`, for a shape's dates in a format, `format`, for how a shape spells
# names and what's wrong with a document, and `collections`, calls no C, and names nothing that opens a file or a socket. `time` reads the system's zone database for a zone a document names, as it does for one
# in JSON.
sed 's|//.*||; /^import std\/time *$/d; /^import std\/format { Casing, Invalid, Located, TooLarge } *$/d; /^import std\/collections { Map, MutMap, MutSet } *$/d' lib/xml.slop >"$work/code"
check "the library reaches no file, socket, process or C" sh -c "! grep -nE '(^|[^A-Za-z.])(fs|env|stdin|stdout|stderr|program)\.|^import |^extern |blocking fn' '$work/code'"

if [ "${1:-}" = "--cross" ]; then
    if ! command -v python3 >/dev/null; then
        echo "SKIPPED --cross: there's no python3"
    else
        awk -F'\t' 'NF == 5 { print $2 ": " }' tests/xml/conformance.tsv >"$work/differs"
        sed -E '/: ok /!s/: .*/: invalid/' tests/xml/conformance.expect | grep -v -F -f "$work/differs" >"$work/ours"
        python3 -I tests/xml/cross.py tests/xml/conformance.tsv tests/xml/docs/* >"$work/theirs"
        if cmp -s "$work/ours" "$work/theirs"; then
            pass "expat reads $(grep -c ': ok ' "$work/ours") of them as the same tree, and refuses the other $(grep -c ': invalid' "$work/ours")"
        else
            fail "expat differs"
            diff "$work/ours" "$work/theirs" | head -20
        fi
    fi
fi

if [ "${1:-}" = "--speed" ]; then
    build/sloppy build --release -o "$work/speed" tests/xml/speed.slop || exit 1
    "$work/speed" make "$work/list.xml" 30 || exit 1
    megabytes=$(($(wc -c <"$work/list.xml") / 1000000))
    timed() { # what to call it, then a command
        local what=$1 started ms
        shift
        started=$(date +%s%N)
        "$@" >"$work/said" || fail "$what"
        ms=$((($(date +%s%N) - started) / 1000000))
        echo "$what: $megabytes MB in $ms ms, which is $((megabytes * 1000 / (ms + 1))) MB/s, and it said: $(cat "$work/said")"
    }
    echo "load average: $(cut -d' ' -f1-3 /proc/loadavg)"
    timed "wc -l" wc -l "$work/list.xml"
    timed "events, a piece at a time" "$work/speed" events "$work/list.xml"
    timed "a tree, walked" "$work/speed" tree "$work/list.xml"
    rm -f "$work/list.xml"
fi

if [ "$failures" -gt 0 ]; then
    echo "FAILED tests/xml: $failures"
    exit 1
fi
echo "ok tests/xml"
