#!/usr/bin/env bash
# Kinds of object that share a drop, which is what the runtime knows an object's kind by: that the ones that may go to another core, are refused there, or
# are on a cycle still each get theirs, under ASan with leak checking, in --release, and under ThreadSanitizer, in a program with a few kinds and in one
# with hundreds. What each of a hundred more types or closures of one shape costs a release build. Then hundreds of types that hold themselves through
# value types, lists and maps, which compile in whatever order they're reached and drop all they hold.
set -u
guard_seconds=900
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
work=$PWD/build/drops
rm -rf "$work"
mkdir -p "$work"
test_area="drops"
export SLOPPY_CHECK_LEAKS=1
export SLOPPY_STACK_KB=256

# Builds a program and runs it, leaving what it printed in $work/out, its stderr in $work/err and how it ended in $code.
runs() { # how to build it, then its source
    if ! build/sloppy build "$1" -o "$work/program" "$2" 2>"$work/err"; then
        code=build
        return
    fi
    "$work/program" >"$work/out" 2>"$work/err"
    code=$?
}

# What it printed is what its `// expect:` lines say, and nothing went wrong under the sanitizers. If not, it shows how.
as_expected() { # its source
    sed -n 's,^.*// expect: ,,p' "$1" | diff - "$work/out" >"$work/diff" && [ "$code" = 0 ] && ! grep -q 'Sanitizer\|runtime error\|leaked' "$work/err" && return 0
    echo "exit $code" | cat - "$work/diff" "$work/err" | sed 's/^/  | /' | head -30
    return 1
}

for flavour in --sanitize --release; do
    runs "$flavour" tests/drops/kinds.slop
    check "$flavour: what each kind does, by its own drop" as_expected tests/drops/kinds.slop
    runs "$flavour" tests/drops/closures.slop
    check "$flavour: what each closure does, by its own function or one it shares" as_expected tests/drops/closures.slop
done

# goes with the C path: it says in the C which closures share a function. A strict build has one for each, and what each costs is looked at below.
if has_c_path; then
    # Closures whose C is the same are one function in a build that keeps no names, and each is its own in one that does, for a backtrace.
    build/sloppy emit-c --release tests/drops/closures.slop >"$work/closures.c"
    build/sloppy emit-c tests/drops/closures.slop >"$work/closures_named.c"
    # The functions the closures a function makes have, in some C, in the order it makes them.
    lambdas_in() { # the C, then the function's name
        sed -n "/^static [^;]*_f_$2\\(_lent\\)\\?(.*) {\$/,/^\$/p" "$1" | grep -o '(void \*)lambda_[0-9A-Za-z_]*' | sed 's/(void \*)//'
    }
    same_lambda() { # the C, then two functions
        local one
        one=$(lambdas_in "$1" "$2")
        [ -n "$one" ] && [ "$one" = "$(lambdas_in "$1" "$3")" ]
    }
    other_lambda() { # the C, then two functions, which each make one
        local one other
        one=$(lambdas_in "$1" "$2")
        other=$(lambdas_in "$1" "$3")
        [ -n "$one" ] && [ -n "$other" ] && [ "$one" != "$other" ]
    }
    check "the same lambda in two functions is one" same_lambda "$work/closures.c" above over
    check "and so is one that does nothing" same_lambda "$work/closures.c" quiet still
    check "and one that makes another, which is then one too" same_lambda "$work/closures.c" flipper toggle
    check "but not one that captures an i32 where the other has an int" other_lambda "$work/closures.c" atLeast smallAtLeast
    check "a generic function's lambda is one for the types that are the same in C" test "$(lambdas_in "$work/closures.c" names | sort -u | wc -l)" = 2
    shared=$(lambdas_in "$work/closures.c" above)
    check "and a shared one is written once" test "$(grep -c "^static bool $shared(SlClosure \*self, int64_t sl_a0) {" "$work/closures.c")" = 1
    check "a build that keeps names keeps each" test "$(lambdas_in "$work/closures_named.c" names | sort -u | wc -l)" = 3 -a "$(grep -c '^static [^;]* lambda_[0-9A-Za-z_]*(.*) {$' "$work/closures_named.c")" = 16
    check "with the function it's in in its name" other_lambda "$work/closures_named.c" above over
fi

# ThreadSanitizer needs glibc, so a musl build has nothing to run this with.
if build/sloppy build --tsan -o "$work/tsan" tests/drops/kinds.slop 2>"$work/tsan.build"; then
    TSAN_OPTIONS="halt_on_error=0 exitcode=66" "$work/tsan" >"$work/out" 2>"$work/err"
    code=$?
    check "no races in what goes to another core and what's refused there" as_expected tests/drops/kinds.slop
else
    skip "ThreadSanitizer isn't available here: $(head -1 "$work/tsan.build")"
fi

# goes with the C path: it says in the C which kinds share a drop, a trace_ and a share_. A strict build writes one for each type; what each does is run above, and what each
# costs is looked at below.
if has_c_path; then
    # Which drop a type's objects are made with, in some C: the type is named in a comment where it's declared.
    drop_of() { # the C, then the type
        local id
        id=$(sed -n "s|^typedef struct \(sl_T[0-9]*\) sl_T[0-9]*; /\* $2 \*/\$|\1|p" "$1" | head -1)
        [ -n "$id" ] && grep -o "sl_alloc(sizeof($id), drop_[0-9a-z_]*)" "$1" | head -1 | sed 's/.*, //; s/)$//'
    }
    build/sloppy emit-c tests/drops/kinds.slop >"$work/kinds.c"
    build/sloppy emit-c -g tests/drops/kinds.slop >"$work/kinds_g.c"
    holding=$(drop_of "$work/kinds.c" Holding)
    keeping=$(drop_of "$work/kinds.c" Keeping)
    pointing=$(drop_of "$work/kinds.c" Pointing)
    check "two records the same but for their names have one drop" test -n "$holding" -a "$holding" = "$keeping"
    check "one refused on another core has its own" test -n "$pointing" -a "$pointing" != "$holding"
    check "which is refused, by its own name" grep -q "{$pointing, NULL, \"\`Pointing\`\"}," "$work/kinds.c"
    check "and the other isn't" grep -q "{$holding, share_[0-9]*, NULL}," "$work/kinds.c"
    check "a drop is written once" test "$(grep -c "^static void $holding(SlObj \*o) {" "$work/kinds.c")" = 1
    check "a build for a debugger keeps one for each" test "$(drop_of "$work/kinds_g.c" Holding)" != "$(drop_of "$work/kinds_g.c" Keeping)"
    # How many functions of a kind a table names.
    rows() { # the C, the table, and the kind of function
        sed -n "/^static const $2 /,/^};/p" "$1" | grep -o "$3_[0-9a-z_]*" | sort -u | wc -l
    }
    check "rows of kinds with the same C share a trace_" test "$(rows "$work/kinds.c" SlCycleType trace)" -lt "$(rows "$work/kinds.c" SlCycleType drop)"
    check "and a share_" test "$(rows "$work/kinds.c" SlShareType share)" -lt "$(rows "$work/kinds.c" SlShareType drop)"
    check "but not in a build for a debugger" test "$(rows "$work/kinds_g.c" SlCycleType trace)" = "$(rows "$work/kinds_g.c" SlCycleType drop)" -a "$(rows "$work/kinds_g.c" SlShareType share)" -gt "$(rows "$work/kinds.c" SlShareType share)"
fi

# Hundreds of kinds: records, unions and closures whose drops are the same, ones refused on another core that differ only in their names, which each
# have to keep, and mutable ones on cycles, which each have to be collected.
n=150
many=$work/many.slop
{
    echo "// Made by tests/drops/test.sh."
    echo "import std/collections { Map }"
    echo "import std/tasks { Weak, catchPanic }"
    echo "type Target = { n: int }"
    echo "fn across(f: fn(): string): string {"
    echo "  let answer = catchPanic(() => { scope s { return s.parallel(f).wait() } }) else e { return e.message }"
    echo "  return answer"
    echo "}"
    for i in $(seq 1 $n); do
        echo "type R$i = { name$i: string, items$i: List<string>, n$i: int }"
        echo "type U$i = | A$i { s$i: string } | B$i(int) | C$i"
        echo "type W$i = { to$i: Weak<Target> }"
        echo "mutable type M$i = { var next$i: M$i?, n$i: int }"
        echo "fn kind$i(target: Target, alive: MutList<mutable fn(): bool>): int {"
        echo "  let r = R$i { name$i: \"r$i\", items$i: [\"a\", \"b\"], n$i: $i }"
        echo "  let u: U$i = U$i.A$i { s$i: \"u$i\" }"
        echo "  let w = W$i { to$i: Weak.new(target) }"
        echo "  var score = 0"
        echo "  if across(() => \"\${r.n$i + r.items$i.length}\") == \"$((i + 2))\" { score += 1 }"
        echo "  if across(() => debug(u)) == debug(u) { score += 1 }"
        echo "  if across(() => \"\${w.to$i.get()?.n ?? 0}\") == \"\`W$i\` is only safe on the thread that made it, so it can't go to another core\" { score += 1 }"
        echo "  if (Weak.new(r).get()?.n$i ?? 0) == $i { score += 1 }"
        echo "  if debug(r) == \"R$i { name$i: \\\"r$i\\\", items$i: [\\\"a\\\", \\\"b\\\"], n$i: $i }\" { score += 1 }"
        echo "  let m = M$i { next$i: None, n$i: $i }"
        echo "  m.next$i = Some(M$i { next$i: Some(m), n$i: 0 })"
        echo "  let gone = Weak.new(m)"
        echo "  alive.push(() => gone.get().isSome())"
        echo "  return score"
        echo "}"
    done
    echo "fn main() {"
    echo "  let target = Target { n: 1 }"
    echo "  let alive: MutList<mutable fn(): bool> = MutList.empty()"
    echo "  var score = 0"
    for i in $(seq 1 $n); do echo "  score += kind$i(target, alive)"; done
    echo "  print(\"\${score}\") // expect: $((5 * n))"
    echo "  sleep(Duration.millis(500)) // the collector runs while the program waits"
    echo "  var left = 0"
    echo "  for f in alive { if f() { left += 1 } }"
    echo "  print(\"\${left} \${target.n}\") // expect: 0 1"
    echo "}"
} >"$many"
runs --sanitize "$many"
check "$n kinds of each: what each does, under ASan with leak checking" as_expected "$many"
runs --release "$many"
check "and in --release" as_expected "$many"
# goes with the C path: the same of hundreds.
if has_c_path; then
    build/sloppy emit-c "$many" >"$work/many.c"
    build/sloppy emit-c -g "$many" >"$work/many_g.c"
    # A build for a debugger marks what's generated, so that it's stepped over.
    drops=$(grep -c '^static .*void drop_[0-9a-z_]*(SlObj \*o) {' "$work/many.c")
    drops_g=$(grep -c '^static .*void drop_[0-9a-z_]*(SlObj \*o) {' "$work/many_g.c")
    # Each `W` and each `M` keeps its own, as their rows name them, and each `M?` is a C type of its own. The rest are a handful.
    check "$drops drops, where a build for a debugger has $drops_g" test "$drops" -lt $((2 * n + 40)) -a "$drops_g" -gt $((4 * n))
    r1=$(drop_of "$work/many.c" R1)
    check "the records share one" test -n "$r1" -a "$r1" = "$(drop_of "$work/many.c" R$n)"
    check "and so do the unions" test "$(drop_of "$work/many.c" U1)" = "$(drop_of "$work/many.c" U$n)"
    check "and a drop is written once" test "$(grep -c "^static void $r1(SlObj \*o) {" "$work/many.c")" = 1
fi

# What one more type, or closure, of a shape the program already has costs a release build: its drop, what makes one and what's written of its own, and
# nothing that grows with how many there are. A type with a text, a list and a number took 613 bytes when this was written, a union 553, a closure 173, and one
# that captures a text 342.
of_a_shape() { # which, and how many
    local i kept
    for i in $(seq 1 "$2"); do
        case $1 in
        record)
            echo "type R$i = { name$i: string, items$i: List<string>, n$i: int }"
            echo "fn make$i(s: string): R$i { return R$i { name$i: \"\${s}x\", items$i: [s], n$i: 1 } }"
            ;;
        union)
            echo "type U$i = | A$i { s$i: string } | B$i(int) | C$i"
            echo "fn make$i(s: string): U$i { return U$i.A$i { s$i: \"\${s}x\" } }"
            ;;
        closure) echo "fn make$i(s: string): fn(int): bool { return x => x > 2 }" ;;
        captures) echo "fn make$i(s: string): fn(int): bool { return x => x > s.length }" ;;
        esac
    done
    echo "fn main(args: List<string>) {"
    echo "  let s = args.first() ?? \"a\""
    echo "  var kept = 0"
    for i in $(seq 1 "$2"); do
        case $1 in
        record | union) kept="[make$i(s)].length > args.length" ;;
        *) kept="make$i(s)(kept)" ;;
        esac
        echo "  if $kept { kept += 1 }"
    done
    echo "  print(\"\${kept}\")"
    echo "}"
}
code_and_data() { # which, and how many: the size of that program, without its symbols and the like
    of_a_shape "$1" "$2" >"$work/shape.slop"
    rm -f "$work/shape"
    build/sloppy build --release -o "$work/shape" "$work/shape.slop" 2>"$work/err" || return 1
    size "$work/shape" | awk 'NR == 2 { print $1 + $2 }'
}
for each in record:770 union:700 closure:220 captures:430; do
    what=${each%:*} most=${each#*:}
    few=$(code_and_data "$what" 10) many_more=$(code_and_data "$what" 110)
    cost=$(((${many_more:-0} - ${few:-0}) / 100))
    if [ -n "$few" ] && [ "$cost" -gt 0 ] && [ "$cost" -lt "$most" ]; then
        pass "one more $what of a shape there is costs a release build $cost bytes, under $most"
    else
        fail "one more $what of a shape there is costs a release build $cost bytes, and it should be under $most: $(head -3 "$work/err")"
    fi
done

# Types that hold themselves through value types nested in each other, lists and maps, as a record's field or a variant's value, with the program reaching
# the outer type first or the type that holds it. Whatever a C definition holds by value has to be defined before it, at any depth, whichever is
# reached first, and each drop has to release what it holds.
wrapped_type() { # a wrapper, and what it wraps
    case $1 in
    opt) echo "Option<$2>" ;;
    ok) echo "Result<$2, string>" ;;
    err) echo "Result<int, $2>" ;;
    list) echo "List<$2>" ;;
    map) echo "Map<string, $2>" ;;
    or) echo "$2 | int" ;;
    pair) echo "($2, string)" ;;
    esac
}
wrapped_value() { # a wrapper, a value of what it wraps, and an empty one of that
    case $1 in
    opt) echo "Some($2)" ;;
    ok) echo "Ok($2)" ;;
    err) echo "Err($2)" ;;
    list) echo "[$2]" ;;
    map) echo "Map.empty().put(\"k\", $2)" ;;
    or) echo "$2" ;;
    pair) echo "($2, \"\${\"p\"}q\")" ;;
    esac
}
wrapped_empty() { # a wrapper, and an empty value of what it wraps
    case $1 in
    opt) echo "None" ;;
    ok) echo "Err(\"\${\"e\"}f\")" ;;
    err) echo "Ok(1)" ;;
    list) echo "[]" ;;
    map) echo "Map.empty()" ;;
    or) echo "0" ;;
    pair) echo "($2, \"\${\"p\"}q\")" ;;
    esac
}
empty_of() { # wrappers, outermost first. Fails if there's no value without the type in it, as for a pair of it
    [ $# -gt 0 ] || return 1
    if [ "$1" = pair ]; then
        local inner
        shift
        inner=$(empty_of "$@") || return 1
        wrapped_empty pair "$inner"
    else
        wrapped_empty "$1"
    fi
}
# One shape: its number, whether it's a record or a union, and its wrappers, outermost first.
shape() {
    local i=$1 holder=$2
    shift 2
    local node="N$i" type="N$i" empty="" value inner
    local -a wrappers=("$@")
    for ((w = ${#wrappers[@]} - 1; w >= 0; w--)); do type=$(wrapped_type "${wrappers[$w]}" "$type"); done
    # An empty one: the outermost wrapper's, or for a pair, a pair with an empty one of what's in it.
    empty=$(empty_of "${wrappers[@]}")
    if [ "$holder" = record ]; then
        echo "type $node = { name: string, held: $type }"
        value="$node { name: \"\${\"a\"}b\", held: $empty }"
    else
        echo "type $node = | Leaf$i(string) | Has$i($type)"
        # Through a function, as `Some(N.Has(x))` where `N? | int` is expected isn't taken as an `N?`.
        echo "fn has$i(held: $type): $node { return $node.Has$i(held) }"
        value="has$i($empty)"
    fi
    for ((w = ${#wrappers[@]} - 1; w >= 0; w--)); do value=$(wrapped_value "${wrappers[$w]}" "$value"); done
    # The outer type first, then the one that holds it.
    echo "fn outer$i(): $type { return $value }"
    echo "fn inner$i(): $node { return $(if [ "$holder" = record ]; then echo "$node { name: \"\${\"c\"}d\", held: outer$i() }"; else echo "has$i(outer$i())"; fi) }"
}
kinds=(opt ok err list map or pair)
nested=$work/nested.slop
count=0
{
    echo "// Made by tests/drops/test.sh."
    echo "import std/collections { Map }"
    calls=()
    for holder in record union; do
        for a in "${kinds[@]}"; do
            for b in "" "${kinds[@]}"; do
                for c in "" "${kinds[@]}"; do
                    [ -z "$b" ] && [ -n "$c" ] && continue
                    # Three deep only for records. A union of types once: a value isn't widened to one inside another.
                    [ -n "$c" ] && [ "$holder" = union ] && continue
                    [ "$(echo "$a $b $c" | grep -o or | wc -l)" -gt 1 ] && continue
                    empty_of $a $b $c >/dev/null || continue
                    count=$((count + 1))
                    shape "$count" "$holder" $a $b $c
                    # Every other one reaches the type that holds itself first.
                    first=outer second=inner
                    [ $((count % 2)) = 0 ] || first=inner second=outer
                    calls+=("  if debug($first$count()).length > 0 && debug($second$count()).length > 0 { done += 1 }")
                done
            done
        done
    done
    echo "fn main() {"
    echo "  var done = 0"
    printf '%s\n' "${calls[@]}"
    echo "  print(\"\${done}\") // expect: $count"
    echo "}"
} >"$nested"
runs --sanitize "$nested"
check "$count shapes nested in value types, lists and maps, whichever is reached first, under ASan with leak checking" as_expected "$nested"

# A cycle left at the end is named by its own kinds and fields, though their C is the same: through a mutable record, through a `MutList` and
# through a closure's `var`. A report names 20 at most.
k=6
leaks=$work/leaks.slop
{
    echo "// Made by tests/drops/test.sh."
    echo "import std/collections { Map }"
    for i in $(seq 1 $k); do
        echo "mutable type L$i = { var next$i: L$i?, n$i: int }"
        echo "type K$i = { kids: MutList<K$i>, n: int }"
        echo "fn leak$i(): int {"
        echo "  let a = L$i { next$i: None, n$i: 1 }"
        echo "  a.next$i = Some(L$i { next$i: Some(a), n$i: 2 })"
        echo "  let k = K$i { kids: MutList.empty(), n: 1 }"
        echo "  k.kids.push(k)"
        echo "  var f$i: mutable fn(int): int = n => n"
        echo "  f$i = n => if n == 0 { 0 } else { f$i(n - 1) }"
        echo "  return f$i(1)"
        echo "}"
    done
    echo "fn main() {"
    for i in $(seq 1 $k); do echo "  print(\"\${leak$i()}\")"; done
    echo "}"
} >"$leaks"
for flavour in --sanitize --release; do
    runs "$flavour" "$leaks"
    named=0
    for i in $(seq 1 $k); do
        grep -q "^leaked cycle: L$i.next$i -> L$i.next$i\$" "$work/err" && named=$((named + 1))
        grep -q "^leaked cycle: MutList<K$i>\[\] -> K$i.kids\$" "$work/err" && named=$((named + 1))
        grep -q "^leaked cycle: closure at .*leaks.slop:[0-9]* captures var f$i\$" "$work/err" && named=$((named + 1))
    done
    lines=$(grep -o 'leaks.slop:[0-9]*' "$work/err" | sort -u | wc -l)
    if [ "$named" = $((3 * k)) ] && [ "$lines" = "$k" ] && [ "$code" = 99 ]; then
        pass "$flavour: $((3 * k)) cycles left at the end are each named by their own kinds and fields"
    else
        fail "$flavour: $named of $((3 * k)) cycles left at the end were named by their own kinds and fields, at $lines places, and it exited with $code"
        sed 's/^/  | /' "$work/err" | head -24
    fi
done

finish_tests
