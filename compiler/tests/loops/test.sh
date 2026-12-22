#!/usr/bin/env bash
# `sloppy loops`: what it says of loops whose fate is known, matched on the codes its reasons map to rather than LLVM's wording, which changes between
# versions. Then the layouts it works out for a list of each kind of type, against the C compiler's own `sizeof`, `_Alignof` and `offsetof` for that C.
set -u
guard_seconds=600
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
work=$PWD/build/loops
rm -rf "$work"
mkdir -p "$work"
test_area="loops"
# Its own cache, so the C below is found where this build wrote it.
export XDG_CACHE_HOME=$work/cache

case "${SLOPPY_CC:-clang}" in
*clang*) ;;
*) skip_all "SLOPPY_CC is ${SLOPPY_CC}, and \`sloppy loops\` reads what clang says" ;;
esac
command -v clang >/dev/null || skip_all "there's no clang here"
echo "with $(clang --version | head -1)"
clang_major=$(clang --version | sed -n 's/.*clang version \([0-9]*\).*/\1/p' | head -1)
older_than() { [ -n "$clang_major" ] && [ "$clang_major" -lt "$1" ]; } # a version of clang: whether this one is older

loops() { # what to give it; leaves what it said in $work/out and how it ended in $code
    build/sloppy loops "$@" >"$work/out" 2>"$work/err"
    code=$?
}

# Each `// expect:` is about the loop on the line after it: how it went, then codes of reasons, and of patterns as `pattern:CODE`, and `!CODE` for
# a reason it mustn't give. Any of them can end in `@N`, for what clang N and newer say and older ones don't, and with an older one it's said to be
# not checked.
expected() { # the file, and the name of its report in $work
    local file=$1 tsv=$work/$2.tsv
    loops --machine "tests/loops/$file"
    is "it reports $file" 0 "$code"
    cp "$work/out" "$tsv"
    while IFS= read -r found; do
        line=$((${found%%:*} + 1))
        set -- ${found#*// expect: }
        outcome=$1 needs=""
        shift
        case $outcome in *@*) needs=${outcome#*@} outcome=${outcome%@*} ;; esac
        got=$(awk -F'\t' -v l="$line" '$1 == "loop" && $3 == l { print $4 }' "$tsv")
        if [ -n "$needs" ] && older_than "$needs"; then
            skip "$file line $line: $outcome, as clang $needs says, and clang $clang_major says $got"
        else
            is "$file line $line: $outcome" "$outcome" "$got"
        fi
        for want in "$@"; do
            no="" needs=""
            case $want in *@*) needs=${want#*@} want=${want%@*} ;; esac
            case $want in
            pattern:*) kind=pattern want=${want#pattern:} ;;
            !*) kind=reason want=${want#!} no="no " ;;
            *) kind=reason ;;
            esac
            if [ -n "$needs" ] && older_than "$needs"; then
                skip "$file line $line: $no$kind $want, which clang $needs gives and clang $clang_major doesn't"
                continue
            fi
            check "$file line $line: $no$kind $want" awk -F'\t' -v l="$line" -v k="$kind" -v w="$want" -v absent="${no:+1}" '$1 == k && $3 == l && $4 == w { found = 1 } END { exit absent ? found : !found }' "$tsv"
        done
    done < <(grep -n '// expect: ' "tests/loops/$file")
}
expected known.slop known
# And with tasks, where a panic returns.
expected tasks.slop tasks
check "a reason from how Sloppy builds a program says so" awk -F'\t' '$1 == "reason" && $4 == "bounds-check-known" && $5 == "generator" { found = 1 } END { exit !found }' "$work/known.tsv"
unused=$(grep -n 'for x in xs { total = total +% x }' tests/loops/known.slop | cut -d: -f1)
check "a loop nothing calls isn't reported" awk -F'\t' -v l="$unused" '$1 == "loop" && $3 == l { found = 1 } END { exit found }' "$work/known.tsv"

loops tests/loops/known.slop
is "it reports a program in words" 0 "$code"
check "it says how wide a vectorized loop went" grep -q '^  vectorized: [0-9]* items at a time' "$work/out"
check "it names what's from how Sloppy builds a program" grep -q '^From how Sloppy builds a program, not from this one' "$work/out"
check "it shows a type's layout" grep -q '^  Item: an object of 48 bytes' "$work/out"
check "it says nothing was measured" grep -q 'nothing here was measured' "$work/out"

loops --machine tests/loops/layout.slop
is "it reports the layouts" 0 "$code"
cp "$work/out" "$work/layout.tsv"
# The program's C as this build wrote it, in its directory below the compiler's, which has the headers, and an assertion for each number it gave, which only compiles if the C compiler agrees.
# A strict build writes no C, and lays out its values as C does: there it's the C that `emit-c` writes of the same build, with the runtime's headers.
generated=$(ls -t "$XDG_CACHE_HOME"/sloppy/*/programs/layout-*/layout-release.c 2>/dev/null | head -1)
headers=${generated%/programs/*}
# With SLOPPY_NO_C=1 there's no C to check them against, which is how it will be once the C generator is gone.
no_c=false
[ "${SLOPPY_NO_C:-}" = 1 ] && no_c=true
if $no_c; then
    skip "the layouts against the C compiler's: with SLOPPY_NO_C=1 there's no C of the program"
elif [ -z "$generated" ]; then
    build/sloppy emit-c --release -g tests/loops/layout.slop >"$work/layout-release.c" 2>"$work/emit.err" && generated=$work/layout-release.c headers=$PWD/runtime
fi
$no_c || check "the build's C is there to check against" test -n "$generated"
if ! $no_c && [ -n "$generated" ]; then
    {
        cat "$generated"
        echo '#include <stddef.h>'
        awk -F'\t' '
            $1 == "layout" && $3 != "" { n++; printf "_Static_assert(sizeof(%s) == %s, \"size of %s\");\n_Static_assert(_Alignof(%s) == %s, \"alignment of %s\");\n", $3, $5, $2, $3, $6, $2 }
            $1 == "field" && $3 != "" { n++; printf "_Static_assert(offsetof(%s, %s) == %s, \"where %s.%s is\");\n_Static_assert(sizeof(((%s *)0)->%s) == %s, \"size of %s.%s\");\n", $3, $5, $6, $2, $4, $3, $5, $7, $2, $4 }
        ' "$work/layout.tsv"
    } >"$work/asserted.c"
    asserted=$(grep -c '^_Static_assert' "$work/asserted.c")
    check "there are numbers to check: $asserted" test "$asserted" -gt 60
    clang -std=gnu11 -w -fsyntax-only -D_GNU_SOURCE -I "$headers" "$work/asserted.c" 2>"$work/clang.err"
    clang_code=$?
    is "the C compiler agrees with every size, alignment and offset" 0 "$clang_code"
    [ "$clang_code" = 0 ] || sed 's/^/  | /' "$work/clang.err" | head -20
    # And that the assertions can fail, so the check above isn't empty.
    sed 's/^_Static_assert(sizeof(\(sl_T[0-9]*\)) == \([0-9]*\),/_Static_assert(sizeof(\1) == \2 + 8,/' "$work/asserted.c" >"$work/wrong.c"
    check "a wrong size is caught" sh -c "! clang -std=gnu11 -w -fsyntax-only -D_GNU_SOURCE -I '$headers' '$work/wrong.c' 2>/dev/null"
fi
for t in 'Flags	sl_T[0-9]*	object	64	8	1	14' 'Shape	sl_T[0-9]*	object	48	8	1	4' 'Flags?	sl_T[0-9]*	value	16	8	1	7' 'Node	sl_T[0-9]*	object	48	8	1	0' 'int | string	sl_T[0-9]*	value	16	8	1	4'; do
    check "layout: $t" grep -q "^layout	$t\$" "$work/layout.tsv"
done

loops --std --machine tests/loops/std.slop
is "it reports the standard library's loops when asked" 0 "$code"
check "a loop of the prelude's is there" awk -F'\t' '$1 == "loop" && $8 == "std" && $2 == "<prelude>" { found = 1 } END { exit !found }' "$work/out"
loops --machine tests/loops/std.slop
check "and isn't without --std" sh -c "! grep -q '	std	' '$work/out'"

build/sloppy build --std tests/loops/std.slop >"$work/out" 2>&1
is "--std is only for loops" 2 "$?"
# Through C, it's clang's remarks it reads. A strict build's are LLVM's, from the kit's writer, whatever SLOPPY_CC says.
if $no_c; then
    skip "another C compiler is refused by \`--backend c\`, which SLOPPY_NO_C=1 refuses"
else
    SLOPPY_CC=gcc build/sloppy loops --backend c tests/loops/std.slop >"$work/out" 2>&1
    code=$?
    is "another C compiler is refused" 1 "$code"
    check "and it says why" grep -q 'reads what clang says' "$work/out"
fi
check "nothing is left behind" sh -c "! ls -d '$XDG_CACHE_HOME'/sloppy/loops-* 2>/dev/null"

if [ "$failures" -gt 0 ]; then
    echo "FAILED tests/loops: $failures"
    exit 1
fi
echo "ok tests/loops"
