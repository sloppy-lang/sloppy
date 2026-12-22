#!/usr/bin/env bash
# `sloppy test --counters` and `--bench`: runtime/counters.c on its own under ASan and UBSan with leak checking, the kernel refusing it through a seccomp
# filter, and test programs that count. Counts vary from run to run, so what's checked is their shape and that they're sane, never what they come to.
#
#   tests/counters/test.sh --unit    only the module on its own, which is what tests/counters/mutants.tsv needs
set -u
guard_seconds=900
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
test_area="counters"
work=$PWD/build/counters
rm -rf "$work"
mkdir -p "$work"
export SLOPPY_CHECK_LEAKS=1 SLOPPY_BENCH_MS=100
here=tests/counters

# On musl, tests/image/musl_cc.sh makes the sanitizers what musl can do, and is gcc, whose warnings aren't clang's, so they don't stop it there.
cc=${SLOPPY_CC:-clang}
strict=-Werror
[ -n "${SLOPPY_CC:-}" ] && strict=
"$cc" -g -O1 -Wall -Wextra $strict -fsanitize=address,undefined -fno-sanitize-recover=undefined -fno-omit-frame-pointer -pthread "$here/unit.c" -o "$work/unit" -lm || exit 1
"$cc" -O2 -Wall $strict "$here/refuse.c" -o "$work/refuse" || exit 1
"$work/refuse" true || skip_all "this kernel won't take a seccomp filter, which the refusals are checked with"

# The kernel may not let this machine count, as in a container: then only what it says about that can be checked.
counting=true
"$work/unit" probe >"$work/probe" 2>&1 || counting=false

ASAN_OPTIONS=detect_leaks=1 "$work/refuse" "$work/unit" refused >"$work/refused" 2>&1
code=$?
if [ "$code" -eq 0 ] && grep -q '^all passed$' "$work/refused"; then
    pass "the module, refused by the kernel: $(grep -c '^ok ' "$work/refused") checks"
else
    fail "the module, refused by the kernel: exit code $code"
    sed 's/^/  | /' "$work/refused" | tail -20
fi
# Where the setting allows it, the CPU's counters are there and nothing filters system calls, a refusal is the module's own doing.
allowed=false
if [ "$(cat /proc/sys/kernel/perf_event_paranoid 2>/dev/null || echo 9)" -le 2 ] && ls /sys/bus/event_source/devices/cpu*/events/instructions >/dev/null 2>&1 && grep -q '^Seccomp:[[:space:]]*0$' /proc/self/status; then
    allowed=true
fi
if ! $counting; then
    if $allowed; then
        fail "this machine allows counting, and the module couldn't: $(cat "$work/probe")"
    else
        skip "counting itself, as this machine doesn't: $(cat "$work/probe")"
    fi
fi
if $counting; then
    ASAN_OPTIONS=detect_leaks=1 nice -n 19 "$work/unit" >"$work/unit.out" 2>&1
    code=$?
    if [ "$code" -eq 0 ] && grep -q '^all passed$' "$work/unit.out"; then
        pass "the module on its own, from one thread and nine: $(grep -c '^ok ' "$work/unit.out") checks"
    else
        fail "the module on its own: exit code $code"
        grep -v '^ok ' "$work/unit.out" | sed 's/^/  | /' | tail -30
    fi
fi
[ "${1:-}" = --unit ] && finish_tests

sanitizers() { # a file, which has to have nothing from a sanitizer or the leak check in it
    ! grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked ' "$1"
}

# Each counters line, as `--machine` writes it, has to be sane: whatever it counted, more than nothing, and no more misses than there were chances to miss.
sane_lines() { # a file of `--machine` output
    awk -F'\t' '
        $1 == "counters" || $1 == "bench" {
            lines++
            delete v
            for (i = 3; i <= NF; i++) if (split($i, kv, "=") == 2) v[kv[1]] = kv[2]
            if ("refused" in v) { bad = bad "\n" $2 " was refused: " v["refused"]; next }
            if (!("instructions" in v) || v["instructions"] <= 0) bad = bad "\n" $2 " counted no instructions"
            if (("cache_misses" in v) && v["cache_misses"] > v["cache_references"]) bad = bad "\n" $2 " has more cache misses than references"
            if (("l1d_load_misses" in v) && v["l1d_load_misses"] > v["l1d_loads"]) bad = bad "\n" $2 " has more L1 misses than loads"
            if (("branch_misses" in v) && v["branch_misses"] > v["branches"]) bad = bad "\n" $2 " has more branch misses than branches"
            if (v["counted"] < 0 || v["counted"] > 1) bad = bad "\n" $2 " was counted for " v["counted"] " of the time"
            if (("ipc" in v) && (v["ipc"] <= 0 || v["ipc"] > 16)) bad = bad "\n" $2 " did " v["ipc"] " instructions a cycle"
        }
        END { if (lines == 0) bad = "no counters lines"; if (bad != "") { print bad; exit 1 } }' "$1"
}

if $counting; then
    # Per test, under the sanitizers: work that gives nothing, other cores, a child, a failure and a panic.
    build/sloppy test --counters --sanitize --machine "$here/shapes.slop" >"$work/shapes" 2>&1
    is "--counters keeps the exit code of a failing test" 1 "$?"
    check "a counters line follows each test's line" awk -F'\t' '
        $1 == "test" { if (open != "") exit 1; open = $3 }
        $1 == "counters" { if ($2 != open) exit 1; open = ""; n++ }
        END { exit open != "" || n != 5 }' "$work/shapes"
    check "and each is sane" sane_lines "$work/shapes"
    check "and the sanitizers had nothing to say" sanitizers "$work/shapes"
    # Eight cores each spin 3 million times, so far more instructions than one could have run in the time.
    cores=$(awk -F'\t' '$1 == "counters" && $2 == "on other cores" { for (i = 3; i <= NF; i++) if ($i ~ /^instructions=/) { sub(/instructions=/, "", $i); print int($i) } }' "$work/shapes")
    check "work on other cores is counted ($cores instructions)" [ "${cores:-0}" -gt 24000000 ]
    child=$(awk -F'\t' '$1 == "counters" && $2 == "in a child" { for (i = 3; i <= NF; i++) if ($i ~ /^instructions=/) { sub(/instructions=/, "", $i); print int($i) } }' "$work/shapes")
    # Its work takes some 20 ms: the counters are in groups that take turns, and in less than 1 ms, as a million turns of its loop are, some never get one.
    check "and so is a test's child ($child instructions)" [ "${child:-0}" -gt 20000000 ]

    build/sloppy test --counters "$here/shapes.slop" >"$work/plain" 2>&1
    check "for a person, a line under each test" awk '
        /^(ok|FAILED)  / { want = 1; next }
        want { if ($0 !~ /^        [0-9]/ || $0 !~ /instructions/) exit 1; want = 0; n++ }
        END { exit n != 5 }' "$work/plain"
    check "a share of the time when it was scaled, or what was too short" sh -c "grep -q 'of the time, and scaled)' '$work/plain' && grep -q 'too short for every group' '$work/plain'"

    # Benchmarks, with the README's sample: only the test that calls `bench`, a line for each, and the records the CPU can't fetch ahead missing far more often.
    build/sloppy test --bench --machine "$here/sums.slop" >"$work/sums" 2>&1
    is "--bench passes" 0 "$?"
    is "it runs only the test that benchmarks" "test pass the sum of x" "$(awk -F'\t' '$1 == "test" { print $1, $2, $3 }' "$work/sums")"
    is "a line for each bench, with its label" "floats,records in order,records jumbled," "$(awk -F'\t' '$1 == "bench" && $2 == "the sum of x" { printf "%s,", $3 }' "$work/sums")"
    check "and each is sane" sane_lines "$work/sums"
    check "the middle half is around the middle, and the least below both" awk -F'\t' '
        $1 == "bench" {
            for (i = 4; i <= NF; i++) if (split($i, kv, "=") == 2) v[kv[1]] = kv[2]
            if (!(v["runs"] >= v["batches"] && v["batches"] >= 5 && v["least_ns"] <= v["low_ns"] && v["low_ns"] <= v["ns"] && v["ns"] <= v["high_ns"] && v["ns"] > 0)) exit 1
            n++
        }
        END { exit n != 3 }' "$work/sums"
    mpki() { awk -F'\t' -v label="$1" '$1 == "bench" && $3 == label { for (i = 4; i <= NF; i++) if ($i ~ /^cache_mpki=/) { sub(/cache_mpki=/, "", $i); print $i } }' "$work/sums"; }
    floats=$(mpki floats) jumbled=$(mpki "records jumbled")
    check "jumbled records miss the cache far more than floats ($jumbled against $floats per 1000 instructions)" awk -v a="$jumbled" -v b="$floats" 'BEGIN { exit !(a > 10 * b && a > 1) }'

    build/sloppy test --bench "$here/sums.slop" >"$work/sums.plain" 2>&1
    check "for a person, each bench says its time and then a run's counters" awk '
        /^bench   the sum of x: [a-z ]+: [0-9.]+ (ns|µs|ms|s) a run, the middle half / { want = 1; n++; next }
        want { if ($0 !~ /^        a run: [0-9.]+ instructions a cycle/) exit 1; want = 0 }
        END { exit n != 3 }' "$work/sums.plain"

    build/sloppy test --bench --sanitize --machine "$here/shapes.slop" >"$work/benched" 2>&1
    is "a panic in a benchmark fails its test" "pass gives nothing,pass on other cores,fail panics in a benchmark," "$(awk -F'\t' '$1 == "test" { printf "%s %s,", $2, $3 }' "$work/benched")"
    check "and the others are sane" sane_lines "$work/benched"
    check "and nothing leaked, after the panic either" sanitizers "$work/benched"
fi

# Refused: each test runs, and it's said once for a person, and on every line for a program.
"$work/refuse" build/sloppy test --counters "$here/sums.slop" >"$work/refused-plain" 2>&1
is "refused, the tests still pass" 0 "$?"
is "and it's said once" 1 "$(grep -c '^        not counted: ' "$work/refused-plain")"
"$work/refuse" build/sloppy test --bench --machine "$here/sums.slop" >"$work/refused-machine" 2>&1
check "and on each line for a program, with the times still there" awk -F'\t' '
    $1 == "bench" { if ($0 !~ /\tns=[0-9.]+\t/ || $0 !~ /\trefused=/) exit 1; n++ }
    END { exit n != 3 }' "$work/refused-machine"

# A library's C is compiled on its own, and the program's file then has fewer system headers before the counters' own, which mustn't make them hidden.
build/sloppy test --counters "$here/library.slop" >"$work/library" 2>&1
is "a test with a library's own C links and runs with --counters" 0 "$?"
build/sloppy test --bench "$here/library.slop" >"$work/library-bench" 2>&1
is "and with --bench" 0 "$?"

# Nothing of it anywhere else, by what each program links. A test runner refers to the counters weakly, which nm lists too, so only what's defined
# counts.
# goes with the C path: `c`, which links the same.
for backend in default $(has_c_path && echo c); do
    tests=$(built_test_program build/sloppy $backend "$here/sums.slop" "$work/symbols-$backend")
    check "a test program built without either has none of it ($backend)" sh -c "[ -n '$tests' ] && nm --defined-only '$tests' | grep -q ' T main\$' && ! nm --defined-only '$tests' | grep -q 'perf_event\|sl_bench_start\|sl_counters'"
    flag=(--backend "$backend")
    [ "$backend" = default ] && flag=()
    build/sloppy build "${flag[@]}" -o "$work/plain-$backend" tests/image/plain.slop >"$work/plain-$backend.log" 2>&1
    check "and neither has a program ($backend)" sh -c "nm --defined-only '$work/plain-$backend' | grep -q ' T main\$' && ! nm --defined-only '$work/plain-$backend' | grep -q 'perf_event\|sl_bench\|sl_counters'"
done
build/sloppy test --bench --jobs 2 "$here/sums.slop" >"$work/jobs" 2>&1
is "--bench refuses --jobs" 2 "$?"
check "and says why" grep -q 'one benchmark at a time' "$work/jobs"

# In a project, each package's run is told.
project=$work/project
mkdir -p "$project/src/sums"
: >"$project/sloppy.scoop"
cp "$here/sums.slop" "$project/src/sums/sums.slop"
(cd "$project" && "$OLDPWD/build/sloppy" test --counters --machine) >"$work/project.out" 2>&1
is "a project's packages are counted too" 2 "$(grep -c $'^counters\t' "$work/project.out")"

finish_tests
