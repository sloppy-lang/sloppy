#!/usr/bin/env bash
# `import std/xsd`: the tests in tests/xsd/xsd.slop, then tool.slop on every schema and document in cases/, whose answers are cases.expect, and on every schema in
# refused/, whose answers are refused.expect. All of it under ASan and UBSan with leak checking, and then with --release, whose free lists ASan bypasses.
# XSD_FUZZ says how many schemas to fuzz with under the sanitizers, and --release gets five times that.
# A document named ok-* has to be valid and one named bad-* invalid, whatever cases.expect says, and each is checked three ways that have to agree.
#
#   tests/xsd/test.sh --cross    also asks xmllint, which is libxml2, about every case, and then about thousands of documents made by changing the valid ones
#                                (XSD_MUTANTS says how many for each case, 40 unless given). It's not part of the suite, as the answer would then depend on
#                                the libxml2 that's installed. Where the two are known to differ is in cases/*/xmllint-differs.tsv and differ.py.
#   tests/xsd/test.sh --speed    also times checking 30 MB, beside xmllint if it's there. It checks nothing, as the answer depends on what else is running.
#   tests/xsd/test.sh --accept   writes cases.expect and refused.expect from what the tool says now, to be read before it's committed.
#
# For tests/mutate.sh, with what this checks. Building the compiler each time is most of what each one takes:
#   tests/mutate.sh --timeout 600 tests/xsd/mutants.tsv -- bash -c 'mkdir -p build && sql/deps.sh && odin build src -out:build/sloppy -debug && kit/build.sh && XSD_FLAVOURS=--release tests/xsd/test.sh'
set -u
guard_seconds=1500
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
work=$PWD/build/xsd
rm -rf "$work"
mkdir -p "$work"
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$PWD/build/xdg}
export SLOPPY_CHECK_LEAKS=1
export LC_ALL=C # so a `*` lists files in the same order on every machine

test_area="xsd"
clean() { ! grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked \|panic' "$1"; }

# What the tool says about every case, in one file.
cases() { # the tool, then where to write
    local dir name
    for dir in tests/xsd/cases/*/; do
        name=$(basename "$dir")
        echo "== $name"
        timeout -k 5 300 "$1" check "$dir/schema.xsd" "$dir"/ok-*.xml "$dir"/bad-*.xml 2>&1
    done >"$2"
}
refused() {
    local path
    for path in tests/xsd/refused/*.xsd tests/xsd/refused/*/schema.xsd; do
        printf '%s: ' "$(echo "$path" | sed 's|tests/xsd/refused/||; s|/schema.xsd||; s|\.xsd$||')"
        timeout -k 5 60 "$1" load "$path" 2>&1 | sed 's/^[^:]*: //'
    done >"$2"
}

if [ "${1:-}" = "--accept" ]; then
    build/sloppy build --release -o "$work/tool" tests/xsd/tool.slop || exit 1
    cases "$work/tool" tests/xsd/cases.expect
    refused "$work/tool" tests/xsd/refused.expect
    echo "wrote tests/xsd/cases.expect and tests/xsd/refused.expect"
    exit 0
fi

fuzz=${XSD_FUZZ:-20000}
for flavour in ${XSD_FLAVOURS:---sanitize --release}; do
    build/sloppy test "$flavour" tests/xsd/xsd.slop >"$work/out" 2>&1
    code=$?
    if [ "$code" -eq 0 ] && grep -q ', 0 failed' "$work/out" && clean "$work/out"; then
        pass "$flavour: $(tail -1 "$work/out")"
    else
        fail "$flavour: exit code $code"
        grep -v '^ok ' "$work/out" | sed 's/^/  | /' | tail -40
    fi

    build/sloppy build "$flavour" -o "$work/tool" tests/xsd/tool.slop || exit 1
    cases "$work/tool" "$work/said" 2>"$work/err"
    if cmp -s "$work/said" tests/xsd/cases.expect && clean "$work/said"; then
        pass "$flavour: $(grep -c '^ok-\|^bad-' "$work/said") documents against $(grep -c '^== ' "$work/said") schemas come to what they should, in one pass, in pieces and as a tree"
    else
        fail "$flavour: the cases"
        diff tests/xsd/cases.expect "$work/said" | head -30
    fi
    check "$flavour: every ok-* is valid and every bad-* is invalid" sh -c "! grep '^ok-\|^bad-' '$work/said' | grep -v '^ok-[^:]*: valid\$\|^bad-[^:]*: invalid\$'"
    refused "$work/tool" "$work/refused"
    if cmp -s "$work/refused" tests/xsd/refused.expect && clean "$work/refused"; then
        pass "$flavour: $(wc -l <"$work/refused") schemas are refused, each for its reason"
    else
        fail "$flavour: the schemas to refuse"
        diff tests/xsd/refused.expect "$work/refused" | head -30
    fi
    check "$flavour: none of them loads" sh -c "! grep -v ': refused: ' '$work/refused'"
    [ "$flavour" = --release ] && fuzz=$((fuzz * 5))
    timeout -k 5 900 "$work/tool" fuzz "$fuzz" 1 tests/xsd/cases/*/*.xsd tests/xsd/cases/*/ok-*.xml >"$work/fuzzed" 2>&1
    code=$?
    if [ "$code" -eq 0 ] && clean "$work/fuzzed"; then
        pass "$flavour: $(tail -1 "$work/fuzzed")"
    else
        fail "$flavour: fuzzing, with exit code $code"
        tail -30 "$work/fuzzed"
    fi
done

carried build/sloppy tests/image/plain.slop "$work/plain.carries"
check "a program that doesn't import it has none of it" [ -s "$work/plain.carries" ] && check "not even a name" sh -c "! grep -qi 'xsd' '$work/plain.carries'"
printf 'import std/xml\n\nfn main() {\n  let doc = xml.parse("<a><b/></a>").expect("it reads")\n  print("${doc.root.name}")\n}\n' >"$work/reads.slop"
carried build/sloppy "$work/reads.slop" "$work/reads.carries"
check "nor has one that only reads XML" [ -s "$work/reads.carries" ] && check "not even a name there" sh -c "! grep -qi 'xsd' '$work/reads.carries'"
# A schema is only ever read from what it's handed, or from files under one directory: nothing here opens a socket or runs anything.
sed 's|//.*||' lib/xsd.slop >"$work/code"
check "the library reaches no socket, process or C" sh -c "! grep -nE '(^|[^A-Za-z.])(env|stdin|stdout|stderr|program|net|fetch|process)\.|^extern |blocking fn' '$work/code'"
check "and of the file system only reading" sh -c "! grep -noE '(^|[^A-Za-z.])fs\.[a-zA-Z]+' '$work/code' | grep -vE 'fs\.(realPath|exists|isFile|size|readText)$'"

if [ "${1:-}" = "--cross" ]; then
    if ! command -v xmllint >/dev/null || ! command -v python3 >/dev/null; then
        echo "SKIPPED --cross: it needs xmllint and python3"
    else
        if tests/xsd/xmllint.sh >"$work/xmllint" 2>&1; then
            pass "xmllint agrees on every case: $(tail -1 "$work/xmllint")"
        else
            fail "xmllint differs on the cases"
            tail -20 "$work/xmllint"
        fi
        build/sloppy build --release -o "$work/tool" tests/xsd/tool.slop || exit 1
        if nice -n 19 python3 -I tests/xsd/differ.py "$work/tool" "$work/differ" "${XSD_MUTANTS:-40}" tests/xsd/cases >"$work/differed" 2>&1; then
            pass "$(tail -1 "$work/differed")"
        else
            fail "xmllint differs on changed documents"
            tail -40 "$work/differed"
        fi
    fi
fi

if [ "${1:-}" = "--speed" ]; then
    build/sloppy build --release -o "$work/tool" tests/xsd/tool.slop || exit 1
    build/sloppy build --release -o "$work/speed" tests/xsd/speed.slop || exit 1
    "$work/speed" tests/xsd/cases/invoice/ok-full.xml "$work/invoice.xml" 30 || exit 1
    megabytes=$(($(wc -c <"$work/invoice.xml") / 1000000))
    schema=tests/xsd/cases/invoice/schema.xsd
    timed() { # what to call it, then a command
        local what=$1 started ms
        shift
        started=$(date +%s%N)
        "$@" >"$work/said" 2>&1 || fail "$what"
        ms=$((($(date +%s%N) - started) / 1000000))
        echo "$what: $megabytes MB in $ms ms, which is $((megabytes * 1000 / (ms + 1))) MB/s, and it said: $(tail -1 "$work/said" | cut -c1-120)"
    }
    echo "load average: $(cut -d' ' -f1-3 /proc/loadavg)"
    timed "xsd, a megabyte at a time" nice -n 19 "$work/tool" time "$schema" "$work/invoice.xml"
    if command -v xmllint >/dev/null; then
        timed "xmllint --schema --noout" nice -n 19 xmllint --noout --huge --schema "$schema" "$work/invoice.xml"
        timed "xmllint --schema --noout --stream" nice -n 19 xmllint --noout --huge --stream --schema "$schema" "$work/invoice.xml"
    fi
    rm -f "$work/invoice.xml"
fi

if [ "$failures" -gt 0 ]; then
    echo "FAILED tests/xsd: $failures"
    exit 1
fi
echo "ok tests/xsd"
