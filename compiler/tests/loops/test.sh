#!/usr/bin/env bash
# `sloppy loops`: what it says of loops whose fate is known, matched on the codes its reasons map to rather than LLVM's wording, which changes between
# versions. Then the layouts it works out for a list of each kind of type, against layout.expect.
set -u
guard_seconds=600
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
work=$PWD/build/loops
rm -rf "$work"
mkdir -p "$work"
test_area="loops"
export XDG_CACHE_HOME=$work/cache

# The remarks are LLVM's, from the kit's writer, and kit/build.sh takes only an LLVM of the same version as clang, so clang says which it is.
command -v clang >/dev/null || skip_all "there's no clang here, to say which LLVM the kit's is"
echo "with $(clang --version | head -1)"
clang_major=$(clang --version | sed -n 's/.*clang version \([0-9]*\).*/\1/p' | head -1)
older_than() { [ -n "$clang_major" ] && [ "$clang_major" -lt "$1" ]; } # a version of LLVM: whether this one is older

loops() { # what to give it; leaves what it said in $work/out and how it ended in $code
    build/sloppy loops "$@" >"$work/out" 2>"$work/err"
    code=$?
}

# Each `// expect:` is about the loop on the line after it: how it went, then codes of reasons, and of patterns as `pattern:CODE`, and `!CODE` for
# a reason it mustn't give. Any of them can end in `@N`, for what LLVM N and newer say and older ones don't, and with an older one it's said to be
# not checked.
expected() { # the file, and the name of its report in $work
    local file=$1 tsv=$work/$2.tsv
    loops --machine "tests/loops/$file"
    is "it reports $file" 0 "$code"
    cp "$work/out" "$tsv"
    [ "$(uname -m)" = x86_64 ] || { skip "$file, loop by loop: LLVM decides for each processor, and what's expected is for x86-64"; return; }
    while IFS= read -r found; do
        line=$((${found%%:*} + 1))
        set -- ${found#*// expect: }
        outcome=$1 needs=""
        shift
        case $outcome in *@*) needs=${outcome#*@} outcome=${outcome%@*} ;; esac
        got=$(awk -F'\t' -v l="$line" '$1 == "loop" && $3 == l { print $4 }' "$tsv")
        if [ -n "$needs" ] && older_than "$needs"; then
            skip "$file line $line: $outcome, as LLVM $needs says, and LLVM $clang_major says $got"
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
                skip "$file line $line: $no$kind $want, which LLVM $needs gives and LLVM $clang_major doesn't"
                continue
            fi
            check "$file line $line: $no$kind $want" awk -F'\t' -v l="$line" -v k="$kind" -v w="$want" -v absent="${no:+1}" '$1 == k && $3 == l && $4 == w { found = 1 } END { exit absent ? found : !found }' "$tsv"
        done
    done < <(grep -n '// expect: ' "tests/loops/$file")
}
expected known.slop known
for method in entries keys values; do
    check "$method reads the map directly" grep -Fq ".$method()\` reads the map directly" "$work/known.tsv"
done
check "a whole entry still has its list" grep -Fq '.entries()` makes a new list' "$work/known.tsv"
check "a Decimal takes two words" grep -q $'^field\tSale\t.*\tqty\tf_qty\t32\t8\t' "$work/known.tsv"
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
# Every size, alignment and offset, without the names of the types and fields in memory, which are numbered as the build reaches them. layout.expect
# has what C's `sizeof`, `_Alignof` and `offsetof` said of the same structs on x86-64, which ARM64's agree with.
# In bytes' order, as another machine's language has another.
awk -F'\t' 'BEGIN { OFS = FS } $1 == "layout" { $3 = ""; print } $1 == "field" { $3 = $5 = ""; print }' "$work/layout.tsv" | LC_ALL=C sort -u >"$work/layout.said"
if cmp -s tests/loops/layout.expect "$work/layout.said"; then
    pass "each type's size, alignment and offsets are as they should be: $(wc -l <"$work/layout.said") of them"
else
    fail "the layouts aren't what tests/loops/layout.expect says:"
    diff tests/loops/layout.expect "$work/layout.said" | sed 's/^/  | /' | head -20
fi
for t in 'Flags	sl_T[0-9]*	object	64	8	1	14' 'Shape	sl_T[0-9]*	object	48	8	1	4' 'Flags?	sl_T[0-9]*	value	16	8	1	7' 'Node	sl_T[0-9]*	object	48	8	1	0' 'int | string	sl_T[0-9]*	value	16	8	1	4'; do
    check "layout: $t" grep -q "^layout	$t\$" "$work/layout.tsv"
done

loops --std --machine tests/loops/std.slop
is "it reports the standard library's loops when asked" 0 "$code"
check "a loop of the prelude's is there" awk -F'\t' '$1 == "loop" && $8 == "std" && $2 == "<prelude>" { found = 1 } END { exit !found }' "$work/out"
loops --machine tests/loops/std.slop
check "and isn't without --std" sh -c "! grep -q '	std	' '$work/out'"

# LLVM says nothing at all of this one, as the runtime's part of it has no loops either.
printf 'fn main() {\n  print("hello")\n}\n' >"$work/hello.slop"
loops "$work/hello.slop"
is "a program without loops isn't a mistake" 0 "$code"
check "it says that there are none" grep -qx "no loops in this program's own code that LLVM compiled" "$work/out"

build/sloppy build --std tests/loops/std.slop >"$work/out" 2>&1
is "--std is only for loops" 2 "$?"
check "nothing is left behind" sh -c "! ls -d '$XDG_CACHE_HOME'/sloppy/loops-* 2>/dev/null"

# Each keeps LLVM's remarks in a directory of its own in the cache, and the first there makes the cache.
before=$failures
for round in 1 2 3; do
    rm -rf "$work/together"
    mkdir -p "$work/together"
    pids=()
    for i in 1 2 3 4 5 6; do
        XDG_CACHE_HOME=$work/together/cache build/sloppy loops --machine tests/loops/std.slop >"$work/together/$i" 2>&1 &
        pids+=($!)
    done
    for i in 1 2 3 4 5 6; do wait "${pids[i - 1]}" || fail "six at once on an empty cache, round $round: $(head -3 "$work/together/$i")"; done
done
[ "$failures" -gt "$before" ] || pass "several start at once on an empty cache"

if [ "$failures" -gt 0 ]; then
    echo "FAILED tests/loops: $failures"
    exit 1
fi
echo "ok tests/loops"
