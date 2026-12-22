#!/usr/bin/env bash
# `import std/toml`: the tests in tests/toml/toml.slop, then conform.slop on toml-test's cases for TOML 1.0 in cases/, whose answers are cases.expect, and on
# those cut, flipped and spliced. All of it under ASan and UBSan with leak checking, and then with --release, whose free lists ASan bypasses. Then what a
# program with `config` pays for TOML, with the import and without. SLOPPY_TOML_FUZZ says how many texts to fuzz with under the sanitizers, and
# --release gets five times that. Settings files go under build/toml, and nothing else is written.
set -u
guard_seconds=600
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
root=$PWD
work=$PWD/build/toml
rm -rf "$work"
mkdir -p "$work/tree"
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$PWD/build/xdg}
export SLOPPY_CHECK_LEAKS=1

test_area="toml"
clean() { ! grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked ' "$1"; }

fuzz=${SLOPPY_TOML_FUZZ:-100000}
for flavour in ${SLOPPY_TOML_FLAVOURS:---sanitize --release}; do
    TOML_TEST_DIR=$work/tree build/sloppy test "$flavour" tests/toml/toml.slop >"$work/out" 2>&1
    code=$?
    if [ "$code" -eq 0 ] && grep -q ', 0 failed' "$work/out" && clean "$work/out"; then
        pass "$flavour: $(tail -1 "$work/out")"
    else
        fail "$flavour: exit code $code"
        grep -v '^ok ' "$work/out" | cut -c1-400 | sed 's/^/  | /' | tail -40
    fi

    build/sloppy build "$flavour" -o "$work/conform" tests/toml/conform.slop || exit 1
    timeout -k 5 120 "$work/conform" cases tests/toml/cases tests/toml/skipped.tsv >"$work/said" 2>"$work/err"
    code=$?
    if [ "$code" -eq 0 ] && cmp -s "$work/said" tests/toml/cases.expect && clean "$work/err"; then
        pass "$flavour: of toml-test's cases, $(grep -c '^valid/.*: ok$' "$work/said") valid ones read as they should and $(grep -c '^invalid/' "$work/said") invalid ones are refused, $(grep -c ': SKIPPED: ' "$work/said") skipped"
    else
        fail "$flavour: toml-test's cases, with exit code $code"
        diff tests/toml/cases.expect "$work/said" | head -20
        tail -20 "$work/err"
    fi
    [ "$flavour" = --release ] && fuzz=$((fuzz * 5))
    timeout -k 5 600 "$work/conform" fuzz "$fuzz" 1 tests/toml/cases >"$work/fuzzed" 2>&1
    code=$?
    if [ "$code" -eq 0 ] && clean "$work/fuzzed"; then
        pass "$flavour: $(tail -1 "$work/fuzzed")"
    else
        fail "$flavour: fuzzing, with exit code $code"
        tail -30 "$work/fuzzed"
    fi
done

carried build/sloppy tests/image/plain.slop "$work/plain.carries"
check "a program that doesn't import it has none of it" [ -s "$work/plain.carries" ] && check "not even a name" sh -c "! grep -qi 'toml' '$work/plain.carries'"
# Nothing is ever read but what it's handed: the library imports only `collections`, `decimal`, `format`, `json`, `shape` and `time`, calls no C, and names nothing that opens a file or a socket.
sed 's|//.*||' lib/toml.slop >"$work/code"
check "the library reaches no file, socket, process or C" sh -c "! grep -nE '(^|[^A-Za-z.])(fs|env|stdin|stdout|stderr|program)\.|^extern |blocking fn' '$work/code' && [ \"\$(grep -c '^import ' '$work/code')\" = 6 ]"

# A program with `config` and no `import std/toml` has no TOML reader in it, and says what a `.toml` file needs.
carried build/sloppy tests/toml/no_import.slop "$work/no_import.carries"
check "a program with only \`config\` has no TOML reader" sh -c "[ -s '$work/no_import.carries' ] && ! grep -q 'inline table\|is here twice' '$work/no_import.carries'"
printf 'port = 9090\n' >"$work/app.toml"
is "and says what a \`.toml\` file needs" "the configuration has 1 problem:
  $work/app.toml: a YAML or TOML file is read in a program that imports \`yaml\` or \`toml\`, and this one doesn't" "$(build/sloppy run tests/toml/no_import.slop "$work/app.toml" 2>&1)"

# A settings file in TOML is read when the program is built, as a `.scoop` one is, so a wrong one doesn't compile.
mkdir -p "$work/built/config"
cat >"$work/built/a.slop" <<'EOF'
import std/config
import std/toml
import std/collections { Map }

type Pool = { max: int = 10, wait: Duration = Duration.seconds(5) }
type App = { port: int = 8080, url: string, pool: Pool = Pool {} }

fn main(): Result<void> {
  let app = try config.load<App>("config/app.toml", profiles: [])
  print("${app.port} ${app.pool.max} ${app.url} ${toml.write(Map.empty())}")
  return Ok()
}
EOF
printf 'prot = 9090\n[pool]\nmax = "many"\n' >"$work/built/config/app.toml"
printf '[pool]\nwait = "soon"\n' >"$work/built/config/app.prod.toml"
build/sloppy check "$work/built/a.slop" >"$work/checked" 2>&1
code=$?
if [ "$code" -eq 1 ] && grep -q "config/app.toml:1:1: error: prot: there's no such setting" "$work/checked" && grep -q "config/app.toml:3:7: error: pool.max: this has to be a whole number, and it's text" "$work/checked" && grep -q "config/app.prod.toml:2:8: error: pool.wait: this isn't a duration" "$work/checked" && [ "$(grep -c ' error: ' "$work/checked")" = 3 ]; then
    pass "a settings file in TOML that's wrong doesn't compile, and each mistake is said in its file"
else
    fail "a wrong settings file in TOML, with exit code $code"
    head -30 "$work/checked"
fi
printf 'port = 9090\nurl = "postgres://localhost/shop"\n[pool]\nmax = 12\n' >"$work/built/config/app.toml"
rm "$work/built/config/app.prod.toml"
is "and a right one is read when the program runs" "9090 12 postgres://localhost/shop " "$(cd "$work/built" && "$root/build/sloppy" run a.slop 2>&1)"

rm -rf "$work"
if [ "$failures" -gt 0 ]; then
    echo "FAILED tests/toml: $failures"
    exit 1
fi
echo "ok tests/toml"
