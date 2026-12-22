#!/usr/bin/env bash
# The compiler as WebAssembly, under Node, says what the native one says: the same output and exit code from `check`, `fmt`, `emit-ll`, `emit-ll --tests`, `lint`, `doc` and what an
# editor asks, over the programs in tests/run, tests/ok and tests/sql, the mistakes in tests/err, the projects, and wide_ints.slop and wide_int_mistakes.slop
# here, which are about whole numbers past the 32 bits its own `int` has. The IR is the same to the byte, names and all.
#
# It doesn't fetch anything. Without Node, or before ./build_wasm.sh has been run once, it's skipped.
set -u
guard_seconds=600
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
test_area="wasm"

# Whether it compiles for WebAssembly at all needs only Odin, so that's checked wherever this runs. A file that calls what WASI hasn't got, and doesn't say
# `#+build !wasi`, fails here, and not first where the site is built.
mkdir -p build
if odin check src -target:wasi_wasm32 >build/wasm-check.log 2>&1; then
    pass "the compiler compiles for WebAssembly"
else
    fail "the compiler doesn't compile for WebAssembly: $(grep -m 8 'Error' build/wasm-check.log)"
    finish_tests
fi

command -v node >/dev/null || skip_all "tests/wasm: there's no node to run WebAssembly with"
node -e 'process.exit(Number(process.versions.node.split(".")[0]) >= 22 ? 0 : 1)' || skip_all "tests/wasm: this needs Node 22 or later, and this is $(node --version)"
if [ ! -x build/wasi-sdk/bin/wasm-ld ] || [ ! -f sql/lib/wasm/sqlite3.o ] || [ ! -f sql/lib/wasm/pg_query.o ]; then
    skip_all "tests/wasm: there's no wasi-sdk in build/ yet. ./build_wasm.sh fetches it, once, and builds SQLite and libpg_query with it"
fi

work=$PWD/build/wasm
rm -rf "$work"
mkdir -p "$work"
if ! ./build_wasm.sh >"$work/build.log" 2>&1; then
    fail "build_wasm.sh"
    tail -20 "$work/build.log"
    finish_tests
fi
pass "build_wasm.sh: build/sloppy.wasm is $(($(wc -c <build/sloppy.wasm) / 1024)) KiB"

# What the runtime's C takes on wasm32, as the page has it, with the libraries site/objects.sh builds for it: what `emit-ll` reads. With
# SQLite's header beside it, the SQLite driver's too: the amalgamation's, where sql/deps.sh left it, or this machine's.
for header in build/sqlite-amalgamation-*/sqlite3.h /usr/include/sqlite3.h; do
    [ -f "$header" ] && cp "$header" "$work/sqlite3.h" && break
done
if ../site/c-sigs.sh "$PWD/build/wasi-sdk/bin/clang" "$work/c-sigs.ll" sl_binary sl_crypto sl_gzip sl_regex sl_system sl_time >"$work/c-sigs.log" 2>&1; then
    pass "c-sigs.sh: what the runtime's C takes on wasm32"
else
    fail "c-sigs.sh: $(tail -3 "$work/c-sigs.log")"
    finish_tests
fi

# A kind, what's on standard input, and the arguments: see compare.mjs.
one() { (IFS=$'\t'; printf '%s\n' "$*"); }
# A program with a rule that calls a function. The native compiler asks it through the kit, as a build does, and this one, before a page
# has the table, leaves it waiting for Run, so their plain `check` and `lint` needn't agree: those are compared as the page's check once it
# has the table (`check --c-sigs`), whose program of rules is IR, and which the native compiler answers in SLOPPY_RULES_DIR as this one reads.
# Which they are is what the native check with the table leaves answers for.
rules_of() {
    local dir
    dir=$work/rules-of/$(printf '%s' "$1" | tr / _)
    mkdir -p "$dir"
    SLOPPY_RULES_DIR=$dir build/sloppy check --machine --c-sigs build/wasm/c-sigs.ll "$1" >/dev/null 2>&1
    compgen -G "$dir/*.answers" >/dev/null && printf '%s\n' "$1"
}
export -f rules_of
export work
grep -lE 'where |inline for' tests/run/*.slop tests/ok/*.slop tests/sql/*.slop tests/err/*.slop tests/wasm/*.slop |
    xargs -P 4 -I{} bash -c 'rules_of {}' | sort >"$work/rule-programs"
asks_rules() { grep -qxF "$1" "$work/rule-programs"; }
{
    for f in tests/run/*.slop tests/ok/*.slop tests/sql/*.slop tests/wasm/*.slop; do
        asks_rules "$f" || one check "" check "$f"
        # goes with the C path: `emit-c`, though not of the one that takes in a directory with links in it: WASI can't say where a link goes, so a
        # link there is left out, and the files differ.
        ! has_c_path || [ "$f" = tests/run/http_static_cache.slop ] || one emit-c "" emit-c "$f"
        one fmt "$f" fmt -
        asks_rules "$f" || one lint "" lint --machine "$f"
    done
    # goes with the C path: the C of a file's tests, for the files that have any.
    ! has_c_path || for f in $(grep -lE '^(sim )?test |^(pub )?fixture ' tests/run/*.slop tests/ok/*.slop tests/sql/*.slop); do
        one "emit-c --tests" "" emit-c --tests "$f"
    done
    # The LLVM IR the page compiles (`emit-ll`), and a file's tests as IR: the same to the byte, or refused alike.
    for f in tests/run/*.slop tests/ok/*.slop tests/sql/*.slop tests/wasm/*.slop; do
        one emit-ll "" emit-ll --c-sigs build/wasm/c-sigs.ll "$f"
    done
    for f in $(grep -lE '^(sim )?test |^(pub )?fixture ' tests/run/*.slop tests/ok/*.slop tests/sql/*.slop); do
        one "emit-ll --tests" "" emit-ll --c-sigs build/wasm/c-sigs.ll --tests "$f"
    done
    # The page's check once it has the table: its programs of rules are IR, as Run's are (`check --c-sigs`), and answered by the same key.
    for f in $(grep -lE 'where |inline for' tests/run/*.slop tests/ok/*.slop) $(grep -v -e ^tests/run/ -e ^tests/ok/ "$work/rule-programs"); do
        one "check --c-sigs" "" check --machine --c-sigs build/wasm/c-sigs.ll "$f"
    done
    for f in tests/err/*.slop tests/wasm/wide_int_mistakes.slop; do
        if ! asks_rules "$f"; then
            one "check, of mistakes" "" check "$f"
            one "check --machine" "" check --machine "$f"
        fi
        one fmt "$f" fmt -
    done
    # Directories that are one program, and projects with packages. Not `symlinked`: a path's real name is something WASI can't be asked for, so a package that's
    # reached through a link and directly is two packages there.
    for d in tests/run/*/ tests/err/*/ tests/sql/*/ tests/projects/*/; do
        [ "$d" = tests/projects/symlinked/ ] && continue
        one "check, of a directory" "" check "${d%/}"
        one "emit-ll, of a directory" "" emit-ll --c-sigs build/wasm/c-sigs.ll "${d%/}"
        # goes with the C path.
        ! has_c_path || one "emit-c, of a directory" "" emit-c "${d%/}"
    done
    one doc "" doc
    one doc "" doc --machine
    for name in time time.Instant string.slice json http List nothing_called_this; do one doc "" doc "$name"; done
    one doc "" reference
    one doc "" version
    one doc "" library-files --machine
    one doc "" check tests/wasm/no_such.slop
    # `size` where it's called, and `firstInWrongWidth`, in wide_ints.slop.
    wide=tests/wasm/wide_ints.slop
    for ask in hover definition references complete; do
        one editor "" "$ask" --machine "$wide:51:9"
        one editor "" "$ask" "$wide:51:9"
        one editor "" "$ask" --machine "$wide:56:10"
    done
    one editor "" rename --machine "$wide:51:9" breadth
    one editor "" symbols --machine "$wide"
    one editor "" symbols tests/run/inline_for.slop
    one editor "" complete --machine tests/run/atom_sqlite.slop:11:3
    one editor tests/wasm/wide_int_mistakes.slop check --machine --stdin-as "$wide" "$wide"
    # What `build` can't make yet, as warnings, for an editor and the page too.
    one "check --machine" "" check --machine tests/wasm/not_built_yet.slop
} >"$work/cases"

# Shared out over a few Nodes, each of which runs its share of the native ones alongside.
shards=4
pids=()
for ((i = 0; i < shards; i++)); do
    awk -v n=$shards -v i=$i 'NR % n == i' "$work/cases" | node tests/wasm/compare.mjs build/sloppy "build/wasm/$i" >"$work/said.$i" 2>"$work/err.$i" &
    pids+=($!)
done
for ((i = 0; i < shards; i++)); do
    wait "${pids[$i]}"
    code=$?
    [ "$code" -le 1 ] || fail "compare.mjs stopped with exit code $code: $(tail -3 "$work/err.$i")"
done

cat "$work"/said.* >"$work/said"
while IFS=$'\t' read -r kind count; do
    if grep -q "^differs"$'\t'"$kind"$'\t' "$work/said"; then continue; fi
    if [ "$count" -gt 0 ]; then pass "$kind: the same $count times"; else fail "$kind: nothing was compared"; fi
done < <(awk -F'\t' '$1 == "same" { n[$2] += $3 } $1 == "differs" { n[$2] += 0 } END { for (k in n) print k "\t" n[k] }' "$work/said" | sort)
while IFS=$'\t' read -r _ kind command how; do
    fail "$kind: \`sloppy $command\`: $how"
done < <(grep "^differs"$'\t' "$work/said")
[ -s "$work/said" ] || fail "nothing was compared"

# The page's Run under this Node with the page's own program.ts: see site/tests/page/test.sh, which says what it
# needs besides what's here, and is skipped without it.
bash ../site/tests/page/test.sh >"$work/page.log" 2>&1
case $? in
0) pass "site/tests/page/test.sh: $(tail -n 1 "$work/page.log")" ;;
77) skip "site/tests/page/test.sh" "$(tail -n 1 "$work/page.log")" ;;
*) fail "site/tests/page/test.sh: $(grep -m 5 FAILED "$work/page.log")" ;;
esac

# What isn't there says so, and isn't mistaken for a file to check.
node tests/wasm/run.mjs build tests/run/hello.slop >"$work/build-out" 2>&1
is "there's no \`build\`, and asking is a usage error" 2 $?
check "which says what this one is" grep -q "the compiler as WebAssembly" "$work/build-out"

finish_tests
