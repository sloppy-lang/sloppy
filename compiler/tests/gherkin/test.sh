#!/usr/bin/env bash
# `import std/gherkin` from outside: scenarios in `.feature` files run as tests, a failed step names its line, and what's wrong in a `.feature`
# file is said there, by `sloppy check` and `sloppy test`, while `sloppy run` and a program without the import never read one.
set -u
guard_seconds=500
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.." || exit 1
ulimit -c 0
sloppy=$PWD/build/sloppy
work=$PWD/build/gherkin
rm -rf "$work"
mkdir -p "$work"
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$PWD/build/xdg}
export SLOPPY_CHECK_LEAKS=1
test_area="gherkin"

# What a run printed, for a failure to show.
shown() { cut -c1-300 "$1" | sed 's/^/  | /' | head -40; }

for flavour in sanitize release; do
    "$sloppy" test "--$flavour" tests/ok/gherkin >"$work/out" 2>&1
    code=$?
    if [ "$code" -eq 0 ] && grep -qx "$(grep -c '^ok      ' "$work/out") passed, 0 failed" "$work/out" && grep -q '^ok      Changes: ' "$work/out" && ! grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked ' "$work/out"; then
        pass "$flavour: each scenario is a test, and they pass"
    else
        fail "$flavour: exit code $code"
        shown "$work/out"
    fi
done

"$sloppy" test --only "Names:" tests/ok/gherkin >"$work/out" 2>&1
check "a scenario's test is named after its feature" grep -q '^4 passed, 0 failed' "$work/out"

# A copy of the sample to break.
project=$work/shop
mkdir -p "$project"
cp tests/ok/gherkin/*.slop "$project/"

said() { # what a run printed, then a line it must have printed
    grep -qF -- "$2" "$1" || { fail "expected: $2"; shown "$1"; return 1; }
}

printf '%s\n' \
    'Feature: Failing' \
    '  Scenario: Too many' \
    '    Given an empty cart' \
    '    When I add 3 of apple' \
    '    Then the cart holds 4 items' \
    '' \
    '  Scenario: Right' \
    '    When I add 2 of apple' \
    '    Then the cart holds 2 items' >"$project/failing.feature"
"$sloppy" test "$project" >"$work/out" 2>&1
code=$?
is "a failed scenario fails the run" 1 "$code"
said "$work/out" "failing.feature:5: the scenario failed at \`Then the cart holds 4 items\`" && pass "a failed step names its line"
said "$work/out" "steps.slop:$(grep -n "assert cart.count() == n" "$project/steps.slop" | cut -d: -f1): assertion failed: cart.count() == n" && pass "and its assertion, where it's written"
said "$work/out" "1 passed, 1 failed" && pass "the next scenario runs"

# A step that fails with an `Err`, through `try`, names the line it's on.
cat >>"$project/steps.slop" <<'EOF'

step "it can't be done" {
  return Err(Error("not today"))
}
EOF
printf '%s\n' 'Feature: Erring' '  Scenario: No' '    Given it can'"'"'t be done' >"$project/failing.feature"
"$sloppy" test "$project" >"$work/out" 2>&1
said "$work/out" "failing.feature:3: test failed with an error: not today" && pass "an Err from a step is said at its line"
rm "$project/failing.feature"

# Mistakes in a `.feature` file, each said where it is, with what to write.
printf '%s\n' \
    'Feature: Wrong' \
    '  Scenario: Lines' \
    '    Given an empty cart' \
    '    When I add three of apple' \
    '    And I add a purple pear' \
    '    And a customer aged 12' \
    '    Then the cart holds 4 itemz' \
    '    And these lines' \
    '      | sku   | quantty |' \
    '      | apple | 2       |' \
    '    And these lines' \
    '      | sku   | quantity   |' \
    '      | apple | ${"two"}   |' \
    '    And the customer is' \
    '      | name | Ada |' \
    '      | age  | 30  |' \
    '    And Carol checks out' \
    '    And an empty cart' \
    '      | stray |' \
    '  Scenario Outline: Rows' \
    '    When I add <n> of <fruit>' \
    '    Examples:' \
    '      | n | sku   |' \
    '      | 1 | apple |' >"$project/wrong.feature"
"$sloppy" check "$project" >"$work/check" 2>&1
code=$?
is "sloppy check fails on them" 1 "$code"
said "$work/check" "wrong.feature:4:16: error: \`three\` isn't a whole number, and \`{n}\` takes an \`int\`" && pass "a value that doesn't fit its hole"
said "$work/check" "help: Write a whole number, as \`3\`." && pass "and what to write instead"
said "$work/check" "wrong.feature:5:17: error: \`purple\` isn't one of \`Color\`'s variants" && pass "an enum's variant, by name"
said "$work/check" "wrong.feature:6:25: error: this isn't a valid \`Age\`, which has to satisfy \`self >= 18\`" && pass "a type's rule is asked of what a line says"
said "$work/check" "wrong.feature:7:5: error: no step matches \`the cart holds 4 itemz\`" && pass "a line no step matches"
said "$work/check" "help: The closest step is \`the cart holds {n} items\`." && pass "offers the closest sentence"
said "$work/check" "wrong.feature:9:17: error: \`Line\` has no field \`quantty\`" && pass "an unknown path in a header"
said "$work/check" "help: Did you mean \`quantity\`?" && pass "with the field that's nearest"
said "$work/check" "wrong.feature:13:19: error: the field \`quantity\`: expected \`int\`, but this is \`string\`" && pass "\${...} in a cell is checked as Sloppy, where it's written"
said "$work/check" "wrong.feature:15:9: error: \`Customer\` needs \`address\`, which has no default" && pass "a field that's left out and has no default"
said "$work/check" "wrong.feature:17:9: error: no earlier line of this scenario names \`Carol\`" && pass "a name no line gave"
said "$work/check" "wrong.feature:19:9: error: this line's step takes no table" && pass "a table no step takes"
said "$work/check" "wrong.feature:21:23: error: \`<fruit>\` isn't a column of the examples at line 22" && pass "an outline's column that isn't there"

# A table into a `changes` type, and quoted values in holes.
printf '%s\n' \
    'Feature: Wrong changes' \
    '  Scenario: S' \
    '    Given an order' \
    '    When the order changes' \
    '      | id          | 2       |' \
    '    And the order changes' \
    '      | address.zip | 0151    |' \
    '    And the order changes' \
    '      | home        | Bergen  |' \
    '    And the order changes' \
    '      | home        | ${None} |' \
    '      | home.city   | Bergen  |' \
    '    And the order changes' \
    '      | items[0].sku | a      |' \
    '      | items[2].sku | b      |' \
    '    And the order changes' \
    '      | items[0].quantity | 2 |' \
    '    And I label "apple as pear' >"$project/partial.feature"
"$sloppy" check "$project" >"$work/check" 2>&1
rm "$project/partial.feature"
said "$work/check" "partial.feature:5:9: error: \`ChangeOrder\` can't set \`id\`" && pass "a change can't set what it doesn't list"
said "$work/check" "help: It sets \`note\`, \`nickname\`, \`address.city\`, \`address.street.number\`, \`home.city\`, \`home.zip\`, \`items\`." && pass "and says what it can"
said "$work/check" "partial.feature:7:9: error: \`ChangeOrder\` can't set \`address.zip\`" && pass "nor a field of a record inside it that it doesn't list"
said "$work/check" "partial.feature:9:23: error: \`home\` is a record that can be missing, which a cell can only clear" && pass "a record that can be missing takes only \${None} in its own cell"
said "$work/check" "partial.feature:12:23: error: \`home\` and \`home.city\` are both set, and one is inside the other" && pass "clearing it and setting what's in it is said at the second cell"
said "$work/check" "partial.feature:15:9: error: this row fills \`[2]\` of a list, and not \`[1]\`" && pass "a list a change sets has no gaps"
said "$work/check" "help: Add a row \`items[0].sku\`." && pass "and each of its items is whole"
said "$work/check" "partial.feature:18:17: error: this \`\"\` isn't closed" && pass "a quote in a hole that isn't closed"

# What a change leaves unable to be a record is said by `applyTo` when the scenario runs, with the path, at the step's line.
mother=$work/mother
mkdir -p "$mother"
cp tests/ok/gherkin/*.slop "$mother/"
printf '%s\n' 'Feature: Mother' '  Scenario: Half a home' '    Given an order' '    When the order changes' '      | note      | moving |' '      | home.city | Bergen |' >"$mother/mother.feature"
"$sloppy" test "$mother" >"$work/out" 2>&1
said "$work/out" "mother.feature:4: test failed with an error: home.zip: this has to be set, as there's nothing there to keep" && pass "a merge into a home that isn't there names what it left out"
said "$work/out" "mother.feature:6:21: home.zip: this has to be set, as there's nothing there to keep, where the table sets \`home.city\`" && pass "and points at the cell of the nearest record the table sets"

# Where a failure through a table's step names fields, each is said at the table: the cell that set it, the cells around it, or the table.
placed=$work/placed
mkdir -p "$placed"
printf '%s\n' \
    'import std/gherkin' \
    'import std/format { Problem, Problems }' \
    '' \
    'type Span = { from: int, to: int } where self.to >= self.from' \
    'type Stretch = changes Span { from, to }' \
    'type Line = { sku: string, quantity: int = 1 }' \
    '' \
    'step "the span changes" (change: Stretch) {' \
    '  let _ = try change.applyTo(Span { from: 1, to: 5 })' \
    '}' \
    '' \
    'step "these lines are checked" (lines: List<Line>) {' \
    '  for i, line in lines {' \
    '    if line.quantity > 9 { return Err(Problems { problems: [Problem { fields: ["[${i}].quantity"], code: "too_many", message: "that is too many" }] }) }' \
    '  }' \
    '  if lines.length > 2 { return Err(Problems { problems: [Problem { fields: ["count"], code: "too_long", message: "that is too long" }] }) }' \
    '  if lines.isEmpty() { return Err(Error("no lines")) }' \
    '}' \
    '' \
    'step "a step with no table fails" {' \
    '  return Err(Problems { problems: [Problem { fields: ["anything"], code: "no", message: "not placed" }] })' \
    '}' \
    '' \
    'fn main() {}' >"$placed/steps.slop"
printf '%s\n' \
    'Feature: Placed' \
    '  Scenario: A rule broken' \
    '    When the span changes' \
    '      | from | 2 |' \
    '      | to   | 0 |' \
    '  Scenario: An item of a list' \
    '    When these lines are checked' \
    '      | sku   | quantity |' \
    '      | apple | 2        |' \
    '      | pear  | 12       |' \
    '  Scenario: A field the table has no cell for' \
    '    When these lines are checked' \
    '      | sku   |' \
    '      | apple |' \
    '      | pear  |' \
    '      | plum  |' \
    '  Scenario: An error with no fields' \
    '    When these lines are checked' \
    '      | sku |' \
    '  Scenario: No table' \
    '    When a step with no table fails' >"$placed/placed.feature"
"$sloppy" test "$placed" >"$work/out" 2>&1
said "$work/out" "placed.feature:4:16: from: this value isn't valid" && pass "a rule a change breaks is said at each cell it set"
said "$work/out" "placed.feature:5:16: to: this value isn't valid" && pass "both of them"
said "$work/out" "placed.feature:10:17: [1].quantity: that is too many" && pass "an item's field in a list's table is its cell"
said "$work/out" "placed.feature:13:9: count: that is too long" && pass "a field nothing set is said at the table"
check "an error with no fields is said as it was" sh -c "grep -q 'placed.feature:18: test failed with an error: .no lines' '$work/out' && ! grep -q '^[^ ]*placed.feature:19:[0-9]*: ' '$work/out'"
check "and a step with no table is called as it was" sh -c "grep -q 'placed.feature:21: test failed with an error: anything: not placed' '$work/out' && ! grep -q 'placed.feature:2[01]:[0-9]*: anything' '$work/out'"
carried_by_tests "$sloppy" "$placed" "$work/placed.carries"
check "a step that takes a table is called through what places its failure" grep -qx 'fn placed' "$work/placed.carries"
printf '%s\n' 'Feature: Plain' '  Scenario: No table' '    When a step with no table fails' >"$placed/placed.feature"
carried_by_tests "$sloppy" "$placed" "$work/placed.carries"
check "and a program whose scenarios use no table has none of it" sh -c "[ -s '$work/placed.carries' ] && ! grep -qx 'fn placed' '$work/placed.carries'"

# A field a problem names is looked for under itself before around it: the cells of `home`, of the item `lines[1]`, and of the row `[1]`.
fields=$work/fields
mkdir -p "$fields"
printf '%s\n' \
    'import std/gherkin' \
    'import std/format { Problem, Problems }' \
    '' \
    'type Home = { city: string, zip: string }' \
    'type Item = { sku: string, quantity: int = 1 }' \
    'type Order = { home: Home, lines: List<Item> }' \
    '' \
    'fn says(field: string): Result<void, Problems> {' \
    '  return Err(Problems { problems: [Problem { fields: [field], code: "no", message: "wrong here" }] })' \
    '}' \
    '' \
    'step "the order fails at {field}" (field: string, order: Order) {' \
    '  try says(field)' \
    '}' \
    '' \
    'step "the items fail at {field}" (field: string, items: List<Item>) {' \
    '  try says(field)' \
    '}' \
    '' \
    'fn main() {}' >"$fields/steps.slop"
order_table() { printf '%s\n' '      | home.city         | Oslo  |' '      | home.zip          | 0150  |' '      | lines[0].sku      | apple |' '      | lines[1].sku      | pear  |' '      | lines[1].quantity | 2     |'; }
{
    printf '%s\n' 'Feature: Fields' '  Scenario: A record' '    When the order fails at home'
    order_table
    printf '%s\n' '  Scenario: An item' '    When the order fails at lines[1]'
    order_table
    printf '%s\n' '  Scenario: A row' '    When the items fail at [1]' '      | sku   | quantity |' '      | apple | 1        |' '      | pear  | 2        |'
} >"$fields/fields.feature"
"$sloppy" test "$fields" >"$work/out" 2>&1
is "a record's field is said at the cells under it" "fields.feature:4:29 fields.feature:5:29 " "$(grep -o '^[^ ]*fields.feature:[0-9]*:[0-9]*: home:' "$work/out" | sed 's|^.*/||; s|: home:||' | tr '\n' ' ')"
is "an item of a list at its cells, and not every item's" "fields.feature:14:29 fields.feature:15:29 " "$(grep -o '^[^ ]*fields.feature:[0-9]*:[0-9]*: lines\[1\]:' "$work/out" | sed 's|^.*/||; s|: lines.*||' | tr '\n' ' ')"
is "a row of a list's table at its cells" "fields.feature:20:9 fields.feature:20:17 " "$(grep -o '^[^ ]*fields.feature:[0-9]*:[0-9]*: \[1\]:' "$work/out" | sed 's|^.*/||; s|: \[1\].*||' | tr '\n' ' ')"

# A step that takes a table and passes costs little more than one that gives nothing: its places are one string written out, read only on an
# `Err`. Each place used to be two strings and a tuple, which made what's written for it five times the size.
big=$work/big
mkdir -p "$big"
many_rows() { # what the step's called with, and how many rows
    printf '%s\n' 'import std/gherkin' '' 'type Line = { sku: string, quantity: int, price: int, note: string }' '' 'step "these placed lines" (lines: List<Line>) {' "  assert lines.length == $2" "  assert lines[$(($2 - 1))].note == \"note $2\"" '}' '' 'step "these plain lines" (lines: List<Line>): void {' "  assert lines.length == $2" "  assert lines[$(($2 - 1))].note == \"note $2\"" '}' '' 'fn main() {}' >"$big/a.slop"
    {
        printf '%s\n' 'Feature: Big' '  Scenario: Many' "    Given these $1 lines" '      | sku | quantity | price | note |'
        for i in $(seq 1 "$2"); do printf '      | sku%d | %d | %d | note %d |\n' "$i" "$i" "$i" "$i"; done
    } >"$big/a.feature"
}
# The code and read-only data of its test program, or nothing if it isn't built.
built_size() {
    local program
    rm -rf "$work/big.cache"
    program=$(built_test_program "$sloppy" "$big" "$work/big.cache")
    [ -n "$program" ] && size "$program" | awk 'NR == 2 { print $1 }'
    rm -rf "$work/big.cache"
}
many_rows placed 1
one_placed=$(built_size)
many_rows plain 1
one_plain=$(built_size)
# A row is some 40 nodes of the compiler's own code, so a table is soon more than one function holds: see lab_list_part.
many_rows placed 1500
"$sloppy" test "$big" >"$work/out" 2>&1
is "a scenario with a 1,500-row table builds and passes" 0 "$?"
placed_size=$(($(built_size) - one_placed))
many_rows plain 1500
"$sloppy" test "$big" >"$work/out" 2>&1
is "and in a step that gives nothing" 0 "$?"
plain_size=$(($(built_size) - one_plain))
if [ "$plain_size" -gt 100000 ] && [ "$placed_size" -gt 100000 ] && [ "$placed_size" -lt $((plain_size * 3 / 2)) ]; then
    pass "a 1,500-row table's places add less than half again to what its rows cost ($placed_size bytes, against $plain_size)"
else
    fail "a 1,500-row table's places: its rows cost $placed_size bytes, against $plain_size"
fi

# The same mistakes stop `sloppy test`, which binds the lines the same way.
"$sloppy" test "$project" >"$work/test" 2>&1
is "sloppy test stops on them" 1 "$?"
said "$work/test" "wrong.feature:7:5: error: no step matches" && pass "and says them"

# Building or running a program leaves its tests out, so a broken `.feature` file doesn't stop it.
"$sloppy" run "$project" >"$work/run" 2>&1
code=$?
is "sloppy run doesn't read .feature files" 0 "$code"
[ "$code" -eq 0 ] || shown "$work/run"

# Without the import, a `.feature` file is nothing to the compiler, and a step is something to import.
plain=$work/plain
mkdir -p "$plain"
printf 'fn main() {\n  print("hi")\n}\n\ntest "plain" {\n  assert 1 + 1 == 2\n}\n' >"$plain/main.slop"
cp "$project/wrong.feature" "$plain/"
"$sloppy" check "$plain" >"$work/plain.out" 2>&1
is "a package that doesn't import gherkin never reads a .feature file" 0 "$?"
# Its tests are written, and nothing of a scenario's is, where one with a scenario has what says which step failed.
carried_by_tests "$sloppy" "$plain" "$work/plain.carries"
check "and a test program that doesn't import it has none of it" sh -c "grep -q '^fn [$]test_' '$work/plain.carries' && ! grep -q '^sym lab_call_fn_.*step\|^fn [$]step' '$work/plain.carries'"
carried_by_tests "$sloppy" tests/ok/gherkin "$work/scenarios.carries"
check "where one that does has it" sh -c "grep -q '^sym lab_call_fn_.*step' '$work/scenarios.carries' && grep -q '^fn [$]step' '$work/scenarios.carries'"
printf 'step "a thing" {\n  assert true\n}\n\nfn main() {}\n' >"$plain/main.slop"
"$sloppy" check "$plain" >"$work/plain.out" 2>&1
said "$work/plain.out" "error: a \`step\` comes with \`import std/gherkin\`" && pass "a step without the import says to import it"

# A single file named from its own directory, whose `.feature` file is beside it: `filepath.dir` calls that directory "".
single=$work/single
mkdir -p "$single"
printf '%s\n' 'import std/gherkin' '' 'step "it is {word}" (word: string) {' '  assert word == "here"' '}' '' 'fn main() {}' >"$single/a.slop"
printf '%s\n' 'Feature: Beside' '  Scenario: Here' '    Then it is here' >"$single/a.feature"
(cd "$single" && "$sloppy" test a.slop) >"$work/out" 2>&1
said "$work/out" "ok      Beside: Here" && pass "a file named from its own directory finds its .feature file"

# A test's name is the feature's and the scenario's as written, with a control character as a space, and ` (2)` for a name had already.
printf 'Feature: Cart ${x} \\ "q"\n  Scenario: A\tB\n    Then it is here\n  Scenario: A\tB\n    Then it is here\n' >"$single/a.feature"
(cd "$single" && "$sloppy" test a.slop) >"$work/out" 2>&1
said "$work/out" 'ok      Cart ${x} \ "q": A B' && pass "a scenario's name is kept as written"
said "$work/out" 'ok      Cart ${x} \ "q": A B (2)' && pass "and one had already is told apart"

# A byte order mark before the first line isn't a column.
printf '\357\273\277Then it is here\nFeature: F\n' >"$single/a.feature"
"$sloppy" check "$single/a.slop" >"$work/out" 2>&1
said "$work/out" "a.feature:1:1: error: a \`.feature\` file starts with \`Feature:\`" && pass "a byte order mark doesn't move the first line's columns"

# Steps with no scenario run nothing. That's no mistake, as steps come before what uses them, so a test run warns and goes on, and `sloppy check` says nothing.
for empty in '' '@tagged\nFeature: Nothing yet' 'Feature: Nothing yet'; do
    printf "$empty\n" >"$single/a.feature"
    (cd "$single" && "$sloppy" test a.slop) >"$work/out" 2>&1
    is "steps with no scenario don't fail a test run, with a .feature file of \`$empty\`" 0 "$?"
    said "$work/out" "warning: no scenario runs these steps" || true
done
# A tag is on the line above what it tags, and one with nothing after it is a mistake.
printf '@tagged\n' >"$single/a.feature"
"$sloppy" check "$single/a.slop" >"$work/out" 2>&1
said "$work/out" "a.feature:1:1: error: these tags are on nothing" && pass "tags with nothing under them are a mistake"
rm "$single/a.feature"
(cd "$single" && "$sloppy" test a.slop) >"$work/out" 2>&1
is "steps with no .feature file don't fail a test run" 0 "$?"
said "$work/out" "warning: no \`.feature\` file is beside these steps, so there's no scenario to run" && pass "and it says so"
is "once" 1 "$(grep -c 'warning:' "$work/out")"
"$sloppy" check "$single/a.slop" >"$work/out" 2>&1
is "check leaves them" 0 "$?"

# A project's run chooses packages before checking them, and one with only steps and scenarios is one with tests, in the layer its `.feature` file is in.
proj=$work/project
mkdir -p "$proj/src/names"
printf '%s\n' 'import std/gherkin' '' 'fixture shared(lifetime: .Run): string {' '  provide "golden"' '}' '' 'fixture name(): string {' '  provide "${try use(shared)}-copy"' '}' '' 'step "the name ends in {suffix}" (name: string, suffix: string) {' '  assert name.endsWith(suffix)' '}' >"$proj/src/names/names.slop"
printf '%s\n' 'Feature: Names' '  Scenario: A copy' '    Then the name ends in copy' '  Scenario: Golden' '    Then the name ends in -copy' '  Scenario: Golden' '    Then the name ends in py' >"$proj/src/names/names.feature"
: >"$proj/sloppy.scoop"
(cd "$proj" && "$sloppy" test) >"$work/out" 2>&1
said "$work/out" "3 passed, 0 failed, in 1 package" && pass "a project's run has a package with only scenarios"
(cd "$proj" && "$sloppy" test --only Golden --jobs 2) >"$work/out" 2>&1
said "$work/out" "2 passed, 0 failed, in 1 package" && pass "and --only picks out scenarios before the package is built"
(cd "$proj" && "$sloppy" test --only "Golden (2)") >"$work/out" 2>&1
said "$work/out" "1 passed, 0 failed, in 1 package" && pass "by the names they run as, a second of one name too"
printf '%s\n' 'Feature: Names' >"$proj/src/names/names.feature.empty"
mv "$proj/src/names/names.feature" "$proj/src/names/names.feature.full"
mv "$proj/src/names/names.feature.empty" "$proj/src/names/names.feature"
(cd "$proj" && "$sloppy" test) >"$work/out" 2>&1
said "$work/out" "warning: no scenario runs these steps" && pass "a package whose .feature files have no scenario is run, and says so"
mv "$proj/src/names/names.feature.full" "$proj/src/names/names.feature"
printf 'test "by hand" {\n  assert (try use(name)) == "golden-copy"\n}\n' >"$proj/src/names/unit.slop"
printf '%s\n' 'test: {' '  layers: [' '    .Layer { name: "unit", paths: ["src"], except: ["src/**/*.feature"] },' '    .Layer { name: "acceptance", paths: ["src/**/*.feature"] },' '  ]' '}' >"$proj/sloppy.scoop"
(cd "$proj" && "$sloppy" test --layer acceptance) >"$work/out" 2>&1
said "$work/out" "3 passed, 0 failed, in 1 package" && pass "a .feature file's scenarios are in its own layer"
(cd "$proj" && "$sloppy" test --layer unit) >"$work/out" 2>&1
said "$work/out" "1 passed, 0 failed, in 1 package" && pass "and not in the layer of the steps' file"

# A whole-run fixture that a skipped one's `try` failed in is skipped too, and so is a test that uses it. `--no-skips` makes that a failure.
skips=$work/skips
mkdir -p "$skips"
printf '%s\n' 'fixture server(lifetime: .Run): string {' '  skip "no server here"' '  provide "never"' '}' '' 'fixture golden(lifetime: .Run): string {' '  provide "${try use(server)}/golden"' '}' '' 'test "uses the second" {' '  assert (try use(golden)) != ""' '}' '' 'fn main() {}' >"$skips/a.slop"
"$sloppy" test "$skips/a.slop" >"$work/out" 2>&1
code=$?
if [ "$code" -eq 0 ] && grep -qx 'SKIP    uses the second: no server here' "$work/out" && ! grep -q FAILED "$work/out"; then
    pass "a skip goes through a whole-run fixture that uses the one that skipped"
else
    fail "a skip through two whole-run fixtures: exit code $code"
    shown "$work/out"
fi
"$sloppy" test --no-skips "$skips/a.slop" >"$work/out" 2>&1
is "and --no-skips fails it" 1 "$?"

# Matching a line goes to the places a hole can end, so a long line, matched or not, takes no time to speak of.
slow=$work/slow
mkdir -p "$slow"
printf '%s\n' 'import std/gherkin' '' 'step "{a} and {b} and {c} end" (a: string, b: string, c: string) {' '  assert a != b || c != ""' '}' '' 'step "I add {n} of {sku}" (n: int, sku: string) {' '  assert n > 0 && sku != ""' '}' '' 'fn main() {}' >"$slow/a.slop"
ands=$(printf 'a and %.0s' $(seq 1 1000))
long=$(head -c 200000 /dev/zero | tr '\0' x)
printf 'Feature: Slow\n  Scenario: Ands\n    Given %sx\n  Scenario: Long\n    Given I add 3 of %s\n' "$ands" "$long" >"$slow/a.feature"
# Before this, the first line took 42 s and 3.4 GB at a fifth of this length, and the second 16 s at a fifth.
timeout 20 "$sloppy" check "$slow/a.slop" >"$work/out" 2>&1
is "a line of 6,000 characters no step matches, and a value of 200,000, are checked well within 20 s" 1 "$?"
is "and only the one that matches no step is said" 1 "$(grep -c 'error:' "$work/out")"
said "$work/out" "error: no step matches \`a and a and" && pass "which shows the line in part"

# A row with no cells is said where it's read, which used to crash.
printf '%s\n' 'Feature: Rows' '  Scenario: S' '    Given these lines' '      |' '    And I add 3 of apple' '      |' >"$single/a.feature"
cp "$project/"*.slop "$single/" 2>/dev/null
rm -f "$single/a.slop"
mv "$single/a.feature" "$single/rows.feature"
"$sloppy" check "$single" >"$work/out" 2>&1
is "a table row with no cells is an error, and not a crash" 1 "$?"
said "$work/out" "rows.feature:4:7: error: this row has no cells" && pass "said where the row is"
said "$work/out" "also at build/gherkin/single/rows.feature:6:7" && pass "under a step that takes no table too"
check "and nothing else is said of those lines" grep -qx '1 error' "$work/out"

# Tags: `--tag` runs the scenarios with any of those given, `--except-tag` leaves out those with one, and `@skip` skips one as `skip` does.
# Sorted by byte, capitals first, whatever the machine's language is: a runner's and a desk's differed.
ran_in() { grep -E '^(ok|FAILED|SKIP) ' "$1" | sed -E 's/^(ok|FAILED|SKIP) +//' | LC_ALL=C sort | tr '\n' '|'; }
tagged=$work/tagged
mkdir -p "$tagged"
printf '%s\n' 'import std/gherkin' '' 'step "it is {word}" (word: string) {' '  assert word == "here"' '}' '' 'test "by hand" {' '  assert true' '}' '' 'fn main() {}' >"$tagged/a.slop"
printf '%s\n' \
    '@shop' \
    'Feature: Tags' \
    '  @smoke' \
    '  Scenario: Quick' \
    '    Then it is here' \
    '  @slow @smoke' \
    '  Scenario: Slow and quick' \
    '    Then it is here' \
    '  @skip' \
    '  Scenario: Not yet' \
    '    Then it is nowhere' \
    '  Scenario Outline: Rows' \
    '    Then it is <where>' \
    '    @smoke' \
    '    Examples: tagged' \
    '      | where |' \
    '      | here  |' \
    '    Examples: plain' \
    '      | where |' \
    '      | there |' >"$tagged/a.feature"
"$sloppy" test "$tagged/a.slop" >"$work/out" 2>&1
is "with no --tag, every test, and @skip is a skip that says where it is" "Tags: Not yet: skipped by \`@skip\` at $tagged/a.feature:9|Tags: Quick|Tags: Rows (where: here)|Tags: Rows (where: there)|Tags: Slow and quick|by hand|" "$(ran_in "$work/out")"
said "$work/out" "1 failed" && pass "and an Examples row that doesn't hold fails, as it isn't left out"
"$sloppy" test --tag smoke "$tagged/a.slop" >"$work/out" 2>&1
is "--tag runs what has it, through its examples too, and no test written by hand" "Tags: Quick|Tags: Rows (where: here)|Tags: Slow and quick|" "$(ran_in "$work/out")"
"$sloppy" test --tag @smoke --except-tag slow --jobs 2 "$tagged/a.slop" >"$work/out" 2>&1
is "--except-tag leaves out what has it, with --jobs too" "Tags: Quick|Tags: Rows (where: here)|" "$(ran_in "$work/out")"
"$sloppy" test --tag shop --except-tag skip --only Rows "$tagged/a.slop" >"$work/out" 2>&1
is "a feature's tag is its scenarios', and --only goes with --tag" "Tags: Rows (where: here)|Tags: Rows (where: there)|" "$(ran_in "$work/out")"
# Filters that together choose nothing are an error that names each, as `--only` alone is, so a typo in CI doesn't pass having run nothing.
"$sloppy" test --tag smok "$tagged/a.slop" >"$work/out" 2>&1
is "a --tag that chooses nothing fails the run" 1 "$?"
said "$work/out" "error: no test has the tag \`@smok\`" && pass "and says so"
said "$work/out" "help: No scenario has the tag \`@smok\`. Did you mean \`@smoke\`?" && pass "with the nearest that's there"
"$sloppy" test --only Quick --tag slow "$tagged/a.slop" >"$work/out" 2>&1
is "--only and --tag that choose nothing between them fail the run" 1 "$?"
said "$work/out" "error: no test has \`Quick\` in its name and the tag \`@slow\`" && pass "naming both"
"$sloppy" test --only zzz "$tagged/a.slop" >"$work/out" 2>&1
is "as --only alone does" 1 "$?"
said "$work/out" "error: no test has \`zzz\` in its name" && pass "which says the same as it did"
"$sloppy" test --only Quick --except-tag smoke "$tagged/a.slop" >"$work/out" 2>&1
said "$work/out" "error: no test has \`Quick\` in its name without the tag \`@smoke\`" && pass "and --except-tag too"
for bad in @ "a b"; do
    "$sloppy" test --tag "$bad" "$tagged/a.slop" >"$work/out" 2>&1
    is "a --tag of \`$bad\` is refused, as a tag is one word" 2 "$?"
done
# What a tag holds, as the C that a change to it changes, is written out as a string, so `*/` and quotes in one are only text.
inject=$work/inject
mkdir -p "$inject"
cp "$tagged/a.slop" "$inject/"
printf '%s\n' '@a*/b' 'Feature: Inject' '  @x*/puts("INJECTED");/* @"q\\' '  Scenario: S' '    Then it is here' >"$inject/a.feature"
"$sloppy" test "$inject/a.slop" >"$work/out" 2>&1
is "a tag with \`*/\` and quotes in it builds, and runs nothing of it" "Inject: S|by hand|" "$(ran_in "$work/out")"
check "nothing it says is run" sh -c "! grep -q INJECTED '$work/out'"
"$sloppy" test --tag 'x*/puts("INJECTED");/*' "$inject/a.slop" >"$work/out" 2>&1
is "and it chooses its scenario as any tag does" "Inject: S|" "$(ran_in "$work/out")"
"$sloppy" test --no-skips --only "Not yet" "$tagged/a.slop" >"$work/out" 2>&1
is "--no-skips makes a scenario @skip skips a failure" 1 "$?"
said "$work/out" "skipped, which --no-skips makes a failure: skipped by \`@skip\`" && pass "and says why"
printf '%s\n' 'Feature: T' '  @smoke' '    Given it is here' >"$tagged/a.feature"
"$sloppy" check "$tagged/a.slop" >"$work/out" 2>&1
said "$work/out" "a.feature:2:3: error: these tags are on nothing" && pass "a tag on something that can't have one is a mistake"

# A project's run chooses its packages by the tags its scenarios have, before building any, and says what chose nothing as one package does.
tproj=$work/tagged_project
mkdir -p "$tproj/src/one" "$tproj/src/two"
: >"$tproj/sloppy.scoop"
printf '%s\n' 'import std/gherkin' '' 'step "it is {word}" (word: string) {' '  assert word == "here"' '}' >"$tproj/src/one/one.slop"
printf '%s\n' 'Feature: One' '  @smoke' '  Scenario: Quick' '    Then it is here' '  Scenario: Plain' '    Then it is here' >"$tproj/src/one/one.feature"
printf 'test "two by hand" {\n  assert true\n}\n' >"$tproj/src/two/two.slop"
(cd "$tproj" && "$sloppy" test --tag smoke --jobs 2) >"$work/out" 2>&1
said "$work/out" "1 passed, 0 failed, in 1 package" && pass "a project's run with --tag runs only the packages with that tag"
(cd "$tproj" && "$sloppy" test --tag smok) >"$work/out" 2>&1
is "and one no package has fails the run" 1 "$?"
said "$work/out" "sloppy: no test has the tag \`@smok\`. No scenario has the tag \`@smok\`. Did you mean \`@smoke\`?" && pass "and says so once, with the nearest"
(cd "$tproj" && "$sloppy" test --tag smoke --only Plain) >"$work/out" 2>&1
is "and --only with --tag that choose nothing in a project fail it" 1 "$?"
said "$work/out" "sloppy: no test has \`Plain\` in its name and the tag \`@smoke\`." && pass "naming both, as the test is there and isn't tagged"
printf '%s\n' 'test: {' '  layers: [' '    .Layer { name: "unit", paths: ["src"], except: ["src/**/*.feature"] },' '    .Layer { name: "acceptance", paths: ["src/**/*.feature"] },' '  ]' '}' >"$tproj/sloppy.scoop"
(cd "$tproj" && "$sloppy" test --layer acceptance --except-tag smoke) >"$work/out" 2>&1
said "$work/out" "1 passed, 0 failed, in 1 package" && pass "and with layers"

# Scenarios on PostgreSQL, each from a copy of a database set up once. Without Docker each is skipped, which a `docker` that fails shows anywhere.
mkdir -p "$work/no_docker"
printf '#!/bin/sh\nexit 1\n' >"$work/no_docker/docker"
chmod +x "$work/no_docker/docker"
PATH=$work/no_docker:$PATH "$sloppy" test tests/gherkin/postgres >"$work/out" 2>&1
code=$?
if [ "$code" -eq 0 ] && [ "$(grep -c '^SKIP    Shop: .*: no Docker here$' "$work/out")" -eq 6 ] && ! grep -q 'failed at' "$work/out"; then
    pass "without Docker, every scenario is skipped, through two whole-run fixtures"
else
    fail "without Docker: exit code $code"
    shown "$work/out"
fi
if docker version >/dev/null 2>&1; then
    owned() { docker ps -aq --no-trunc --filter label=sloppy.owner | sort; }
    owned >"$work/before"
    "$sloppy" test --sanitize --jobs 2 tests/gherkin/postgres >"$work/out" 2>&1
    code=$?
    if [ "$code" -eq 0 ] && grep -q '^6 passed, 0 failed' "$work/out" && ! grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked ' "$work/out"; then
        pass "on PostgreSQL in Docker, each scenario from its own copy, two at a time, under the sanitizers"
    else
        fail "on PostgreSQL: exit code $code"
        shown "$work/out"
    fi
    owned >"$work/after"
    # The library removes what a killed program left, so there can be fewer, and none new.
    is "and no container it started is left" "" "$(comm -13 "$work/before" "$work/after")"
else
    skip "PostgreSQL in Docker: there's no Docker here"
fi

# `sloppy test --watch` on a package with steps: what runs again for each change to its `.feature` files and steps, by what each run says.
within() { # seconds, then a command to keep trying
    local deadline=$((SECONDS + $1))
    shift
    until "$@"; do
        [ "$SECONDS" -lt "$deadline" ] || return 1
        sleep 0.05
    done
}
watched=$work/watched
mkdir -p "$watched/tmp"
out=$work/watch.out
runs=0
runs_are() { [ "$(grep -c 'Waiting for a change' "$out")" -ge "$1" ]; }
# The run after the last one, once it's over: the tests it ran, sorted, and what else it said.
next_run() { # what's being waited for
    runs=$((runs + 1))
    within 120 runs_are "$runs" || { fail "$1: there was no run"; shown "$out"; }
    ran=$(awk -v want="$runs" '/Waiting for a change/ { n++; next } n == want - 1 && /^(ok|FAILED|SKIP) / { sub(/^(ok|FAILED|SKIP) +/, ""); print }' "$out" | LC_ALL=C sort | tr '\n' '|')
    said=$(awk -v want="$runs" '/Waiting for a change/ { n++; next } n == want - 1' "$out")
}
# Each file is written beside and renamed into place, so a watcher never sees it half written, which would be a run of its own.
steps() { # what step b checks its number against
    printf '%s\n' 'import std/gherkin' '' 'step "a {n}" (n: int) {' '  assert n > 0' '}' '' 'step "b {n}" (n: int) {' "  assert n > $1" '}' >"$watched/tmp/steps.slop"
    mv "$watched/tmp/steps.slop" "$watched/steps.slop"
}
scenarios() { # what scenario A says, and tags for B
    printf '%s\n' 'Feature: W' '  Scenario: A' "    Given $1" "  ${2:-}" '  Scenario: B' '    Given b 5' >"$watched/tmp/w.feature"
    mv "$watched/tmp/w.feature" "$watched/w.feature"
}
steps 0
(cd "$watched" && exec env --default-signal=INT TMPDIR="$watched/tmp" "$sloppy" test --watch .) >"$out" 2>&1 </dev/null &
watcher=$!
next_run "steps with no .feature file"
case $said in *"no \`.feature\` file is beside these steps"*) pass "watched steps with no .feature file say so" ;; *) fail "watched steps with no .feature file: $said" ;; esac
scenarios "a 1"
next_run "a new .feature file"
is "a new .feature file beside them runs its scenarios" "W: A|W: B|" "$ran"
scenarios "a 2"
next_run "an edit to a scenario's line"
is "an edit to one scenario's line runs that one again, and leaves the other" "W: A|" "$ran"
steps 1
next_run "an edit to a step"
is "an edit to a step runs the scenarios that use it" "W: B|" "$ran"
scenarios "a x"
next_run "a broken line"
case $said in *"w.feature:3:13: error: \`x\` isn't a whole number"*) pass "a broken line's error is said where it is" ;; *) fail "a broken line: $said" ;; esac
scenarios "a 3"
next_run "the line fixed"
is "and once it's fixed, the scenario runs" "W: A|" "$ran"
case $said in *error:*) fail "the fixed line's run still has an error: $said" ;; *) pass "with nothing said of the mistake" ;; esac
scenarios "a 3" "@skip"
next_run "a tag"
is "a tag put on a scenario runs it again, as how it's run has changed" "W: B: skipped by \`@skip\` at w.feature:4|" "$ran"
rm "$watched/w.feature"
next_run "a .feature file taken away"
is "a .feature file taken away runs none of its scenarios" "" "$ran"
case $said in *"no \`.feature\` file is beside these steps"*) pass "and says there's no .feature file again" ;; *) fail "a .feature file taken away: $said" ;; esac
kill -TERM "$watcher"
wait "$watcher" 2>/dev/null

# A watched run asked for a tag runs what has it, as each run is told what was asked.
runs=0
: >"$out" # before the watcher's own shell does, as `next_run` can look sooner than that, and would see the last one's runs
printf '%s\n' 'Feature: W' '  @smoke' '  Scenario: A' '    Given a 1' '  Scenario: B' '    Given b 5' >"$watched/w.feature"
(cd "$watched" && exec env --default-signal=INT TMPDIR="$watched/tmp" "$sloppy" test --watch --tag smoke .) >"$out" 2>&1 </dev/null &
watcher=$!
next_run "a watched run with --tag"
is "a watched run with --tag runs what has it" "W: A|" "$ran"
kill -TERM "$watcher"
wait "$watcher" 2>/dev/null

rm -rf "$work"
finish_tests
