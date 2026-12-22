#!/usr/bin/env bash
# A project's tests in layers, from outside: which tests each layer runs, in what order, what's said of one that fails, and what a watched run does with them.
guard_seconds=300
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.." || exit 1
test_area="layers"
ulimit -c 0
sloppy=$PWD/build/sloppy
work=$PWD/build/layers_run
rm -rf "$work"
mkdir -p "$work"
export LAYER_LOG=$work/log

within() { # seconds, then a command to keep trying
    local deadline=$((SECONDS + $1))
    shift
    until "$@"; do
        [ "$SECONDS" -lt "$deadline" ] || return 1
        sleep 0.05
    done
}

project=$work/project
mkdir -p "$project/src/app" "$project/tests/integration/orders" "$project/tests/e2e" "$project/testdata" "$project/notes"
write_layers() { # what the unit layer leaves out
    cat >"$project/sloppy.scoop" <<EOF
source: "src"
test: {
  layers: [
    .Layer { name: "unit", paths: ["src"]$1 },
    .Layer { name: "ui", paths: ["src/**/*_ui_test.slop"] },
    .Layer { name: "integration", paths: ["tests/integration"] },
    .Layer { name: "e2e", paths: ["tests/e2e"], watch: false },
  ],
  rerunOn: ["testdata/**", "notes/*.txt"],
}
EOF
}
write_layers ', except: ["src/**/*_ui_test.slop"]'
write_unit() { printf 'pub fn two(): int { return 2 }\n\ntest "unit one" {\n  assert two() == %s\n}\n' "$1" >"$project/src/app/app.slop"; }
write_unit 2
cat >"$project/src/app/app_ui_test.slop" <<'EOF'
test "ui one" { assert two() == 2 }
test "ui two" { assert two() + 1 == 3 }
test "ui three" { assert two() + 2 == 4 }
EOF
cat >"$project/tests/integration/orders/orders.slop" <<'EOF'
import std/fs
import std/env

fixture server(lifetime: .Run): int {
  let _ = fs.append(env.get("LAYER_LOG") ?? "/dev/null", "start server\n")
  provide 5432
}

test "orders" { assert try use(server) == 5432 }
EOF
printf 'test "the lot" { assert 1 == 1 }\n' >"$project/tests/e2e/e2e.slop"

run() { (cd "$project" && "$sloppy" test "$@") >"$work/out" 2>&1; }
headings() { grep '^== ' "$work/out" | tr '\n' ' '; }

run
is "every layer: it passes" 0 "$?"
is "in the order they're listed, a package once for each layer it has tests in" "== unit: src/app == ui: src/app == integration: tests/integration/orders == e2e: tests/e2e " "$(headings)"
check "with one total, and a package counted once" grep -qx "6 passed, 0 failed, in 3 packages" "$work/out"

run --layer ui
is "one layer: it passes" 0 "$?"
is "and it's only that one" "== ui: src/app " "$(headings)"
check "with its tests and no others of the package" grep -qx "3 passed, 0 failed, in 1 package" "$work/out"
run --layer integration --layer unit
is "two layers, in the order they're listed and not the order asked" "== unit: src/app == integration: tests/integration/orders " "$(headings)"

# The program is the same whichever tests it's asked for, so nothing's compiled for another layer, or another `--only`.
# goes with the C path: this, so that there's more than one file of C to leave alone.
export SLOPPY_SPLIT_BYTES=1000
run --time --layer unit
run --time --layer ui
# goes with the C path: it compiles the program's C in parts and keeps them. A strict build compiles no C for it at all: it writes the program from what it
# checked, every time, so there it's that nothing says it compiled any.
compiled_nothing() {
    if [ "${SLOPPY_BACKEND:-}" = c ]; then
        grep -q "^  0 of [0-9]* C files compiled" "$work/out"
    else
        grep -q "^strict: link" "$work/out" && ! grep -q "C files compiled" "$work/out"
    fi
}
check "another layer of a package compiles nothing" compiled_nothing
run --time --layer ui --only "ui t"
check "and nor does another --only" compiled_nothing
check "which is only those" grep -qx "2 passed, 0 failed, in 1 package" "$work/out"
check "and not the others" sh -c "! grep -q 'ui one' '$work/out'"
unset SLOPPY_SPLIT_BYTES
run --only "ui t"
is "--only over every layer leaves out a layer with nothing called that" "== ui: src/app " "$(headings)"
run --only "nothing like it"
is "--only that's nothing's name: it fails" 1 "$?"
check "and says so" grep -q 'no test has `nothing like it` in its name' "$work/out"

run --jobs 2 --layer ui
is "--jobs shares out a layer's tests" 0 "$?"
check "each of them once" grep -qx "3 passed, 0 failed, in 1 package" "$work/out"
is "and none twice" 3 "$(grep -c '^ok ' "$work/out")"

run --machine --layer ui --layer e2e
is "--machine names each layer before its packages" "layer	ui package	src/app layer	e2e package	tests/e2e " "$(grep '^layer\|^package' "$work/out" | tr '\n' ' ')"
run --report console --report "junit:$work/r.xml"
is "a report: it passes" 0 "$?"
is "in JUnit a suite is a layer and a package" 'name="unit/src/app" name="ui/src/app" name="integration/tests/integration/orders" name="e2e/tests/e2e" ' "$(grep -o '<testsuite name="[^"]*"' "$work/r.xml" | sed 's/<testsuite //' | tr '\n' ' ')"
check "and the console's headings have the layer" grep -qx "== integration: tests/integration/orders" "$work/out"

write_unit 3
run
is "a layer that fails: so does the run" 1 "$?"
check "and the ones after it are still run" grep -qx "== e2e: tests/e2e" "$work/out"
check "and it's named with where" grep -qx "unit: 1 failed (src/app)" "$work/out"
check "above the total" grep -qx "5 passed, 1 failed, in 3 packages" "$work/out"
run --report console
check "a report names it too" grep -qx "unit: 1 failed (src/app)" "$work/out"
write_unit 2

mkdir -p "$project/tests/other"
printf 'test "stray" { assert 1 == 1 }\n' >"$project/tests/other/stray.slop"
run --layer unit
is "a test in no layer: it fails, whatever was asked for" 1 "$?"
check "and names the file" grep -q "tests/other/stray.slop has tests and is in no layer" "$work/out"
check "with nothing run" sh -c "! grep -q '^== ' '$work/out'"
printf 'pub fn helper(): int { return 1 }\n' >"$project/tests/other/stray.slop"
run --layer unit
is "a file with no tests needs no layer" 0 "$?"
rm -r "$project/tests/other"
write_layers ""
run
is "a test in two layers: it fails" 1 "$?"
check "and names the file and both" grep -q 'src/app/app_ui_test.slop is in two layers, `unit` and `ui`' "$work/out"
write_layers ', except: ["src/**/*_ui_test.slop"]'

run --layer nope
is "a layer there isn't: it fails" 1 "$?"
check "and says which there are" grep -q 'no layer `nope` in this project. It has `unit`, `ui`, `integration`, `e2e`' "$work/out"
run --layer ui src/app
is "--layer with a path: it's refused" 2 "$?"
plain=$work/plain
mkdir -p "$plain/a"
echo 'source: "."' >"$plain/sloppy.scoop"
printf 'test "a" { assert 1 == 1 }\n' >"$plain/a/a.slop"
(cd "$plain" && "$sloppy" test --layer unit) >"$work/out" 2>&1
is "--layer in a project with none: it fails" 1 "$?"
check "and says why" grep -q 'has no `test: { layers: \[...\] }`' "$work/out"
(cd "$plain" && "$sloppy" test) >"$work/out" 2>&1
is "and without layers nothing's different" "== a 1 passed, 0 failed, in 1 package " "$(grep '^==\|package' "$work/out" | tr '\n' ' ')"

sed -i 's/watch: false/watch: 3, colour: 1/' "$project/sloppy.scoop"
run
is "a layer that's written wrong: it fails" 1 "$?"
is "and each thing is said once" "1 1" "$(grep -c 'a layer.s `watch` is `true` or `false`' "$work/out") $(grep -c 'a layer can.t say `colour`' "$work/out")"
write_layers ', except: ["src/**/*_ui_test.slop"]'

# Watched: each layer in order, and none after one that fails, so a unit test that's wrong doesn't start what the integration tests use.
watch_out=$work/watch_out
passes() { grep -c 'that passed. Waiting for a change.' "$watch_out"; }
fails() { grep -c 'that failed. Waiting for a change.' "$watch_out"; }
passes_are() { [ "$(passes)" -eq "$1" ]; }
fails_are() { [ "$(fails)" -eq "$1" ]; }
write_unit 3
: >"$LAYER_LOG"
(cd "$project" && exec env --default-signal=INT "$sloppy" test --watch) >"$watch_out" 2>&1 </dev/null &
watcher=$!
within 120 fails_are 1 || { fail "watched, with a unit test that's wrong: it never said so"; tail -15 "$watch_out"; }
check "watched: the layers after one that fails aren't run" sh -c "! grep -q '^== ui\|^== integration' '$watch_out'"
check "and that's said" grep -qx 'ui, integration wasn.t run, as `unit` comes first' "$watch_out"
is "so what they'd have started wasn't" 0 "$(grep -c 'start server' "$LAYER_LOG")"
write_unit 2
within 120 passes_are 1 || { fail "watched, with it put right: it never passed"; tail -15 "$watch_out"; }
check "watched: then all of them are" grep -qx "== integration: tests/integration/orders" "$watch_out"
is "and what they use is started" 1 "$(grep -c 'start server' "$LAYER_LOG")"
check "but not a layer whose watch is false" sh -c "! grep -q '^== e2e' '$watch_out'"
is "which is said once, at the start" 1 "$(grep -c 'the layer `e2e` isn.t run here' "$watch_out")"

# What isn't source and is named by `rerunOn` starts them again, and what isn't named doesn't.
echo one >"$project/testdata/rows.csv"
within 120 passes_are 2 || { fail "a new file that rerunOn names: nothing ran again"; tail -15 "$watch_out"; }
check "rerunOn: a new file is said to have changed" grep -q 'testdata/\*\* changed' "$watch_out"
echo two >"$project/testdata/rows.csv"
within 120 passes_are 3 || { fail "an edit to a file that rerunOn names: nothing ran again"; tail -15 "$watch_out"; }
mkdir -p "$project/testdata/deep/er"
sleep 0.5
echo three >"$project/testdata/deep/er/more.csv"
within 120 passes_are 4 || { fail "a file in a new directory that rerunOn names: nothing ran again"; tail -15 "$watch_out"; }
echo yes >"$project/notes/a.txt"
within 120 passes_are 5 || { fail "a file a second pattern names: nothing ran again"; tail -15 "$watch_out"; }
echo no >"$project/notes/a.md"
echo no >"$project/tests/unnamed.csv"
sleep 1.5
is "rerunOn: what it doesn't name starts nothing" 5 "$(passes)"
rm "$project/testdata/rows.csv"
within 120 passes_are 6 || { fail "a file that rerunOn names going: nothing ran again"; tail -15 "$watch_out"; }
is "still the one server throughout, as it's kept" 1 "$(grep -c 'start server' "$LAYER_LOG")"
kill -TERM "$watcher"
wait "$watcher"
is "SIGTERM ends the watcher" 143 "$?"

# Asked for by name, a layer that isn't for watching is watched.
(cd "$project" && exec env --default-signal=INT "$sloppy" test --watch --layer e2e) >"$watch_out" 2>&1 </dev/null &
watcher=$!
within 120 passes_are 1 || { fail "watching a layer by name: it never passed"; tail -15 "$watch_out"; }
is "watching a layer by name: it's that one" "== e2e: tests/e2e " "$(grep '^== ' "$watch_out" | tr '\n' ' ')"
kill -TERM "$watcher"
wait "$watcher"

rm -rf "$work"
finish_tests
