#!/usr/bin/env bash
# `import std/yaml`: the tests in tests/yaml/yaml.slop, then conform.slop on the cases in conformance.tsv and the documents in docs/, whose answers are conformance.expect,
# and on those cut, flipped and spliced. All of it under ASan and UBSan with leak checking, and then with --release, whose free lists ASan bypasses. Then what a program
# with `config` pays for YAML, with the import and without. SLOPPY_YAML_FUZZ says how many streams to fuzz with under the sanitizers, and --release gets five times that.
#
#   tests/yaml/test.sh --cross    also asks two other parsers about every case and document, and about each as `import std/yaml` writes it, and fails where they
#                                 differ: the `yaml` package for Node, which reads YAML 1.2, if YAML_NODE_MODULE names its directory or ../site/node_modules
#                                 has it, and Ruby's psych, which is libyaml and reads YAML 1.1. It's not part of the suite, as the answer would then depend
#                                 on what's installed, and it says SKIPPED for one that isn't there.
#   tests/yaml/test.sh --speed    also times reading 5 MB of manifests, and says how fast that was. It checks nothing, as the answer depends on what else is running.
#
# For tests/mutate.sh, with what this checks. Building the compiler each time is most of what each one takes:
#   tests/mutate.sh --timeout 400 tests/yaml/mutants.tsv -- bash -c 'mkdir -p build && sql/deps.sh && odin build src -out:build/sloppy -debug && kit/build.sh && SLOPPY_YAML_FLAVOURS=--sanitize tests/yaml/test.sh'
set -u
guard_seconds=900
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
root=$PWD
work=$PWD/build/yaml
rm -rf "$work"
mkdir -p "$work"
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-$PWD/build/xdg}
export SLOPPY_CHECK_LEAKS=1

test_area="yaml"
clean() { ! grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked \|panic' "$1"; }

fuzz=${SLOPPY_YAML_FUZZ:-20000}
for flavour in ${SLOPPY_YAML_FLAVOURS:---sanitize --release}; do
    build/sloppy test "$flavour" tests/yaml/yaml.slop >"$work/out" 2>&1
    code=$?
    if [ "$code" -eq 0 ] && grep -q ', 0 failed' "$work/out" && clean "$work/out"; then
        pass "$flavour: $(tail -1 "$work/out")"
    else
        fail "$flavour: exit code $code"
        grep -v '^ok ' "$work/out" | sed 's/^/  | /' | tail -40
    fi

    build/sloppy build "$flavour" -o "$work/conform" tests/yaml/conform.slop || exit 1
    timeout -k 5 120 "$work/conform" cases tests/yaml/conformance.tsv >"$work/said" 2>"$work/err"
    code=$?
    timeout -k 5 120 "$work/conform" dump tests/yaml/docs/* >>"$work/said" 2>>"$work/err"
    code=$((code + $?))
    if [ "$code" -eq 0 ] && cmp -s "$work/said" tests/yaml/conformance.expect && clean "$work/err"; then
        pass "$flavour: $(wc -l <"$work/said") cases and documents come to what they should, and are written and read back"
    else
        fail "$flavour: the cases and documents, with exit code $code"
        diff tests/yaml/conformance.expect "$work/said" | head -20
        tail -20 "$work/err"
    fi
    [ "$flavour" = --release ] && fuzz=$((fuzz * 5))
    timeout -k 5 600 "$work/conform" fuzz "$fuzz" 1 tests/yaml/conformance.tsv tests/yaml/docs/* >"$work/fuzzed" 2>&1
    code=$?
    if [ "$code" -eq 0 ] && clean "$work/fuzzed"; then
        pass "$flavour: $(tail -1 "$work/fuzzed")"
    else
        fail "$flavour: fuzzing, with exit code $code"
        tail -30 "$work/fuzzed"
    fi
done

carried build/sloppy tests/image/plain.slop "$work/plain.carries"
check "a program that doesn't import it has none of it" [ -s "$work/plain.carries" ] && check "not even a name" sh -c "! grep -qi 'yaml' '$work/plain.carries'"
# Nothing is ever read but what it's handed: the library imports only `collections`, `format`, `json` and `shape`, calls no C, and names nothing that opens a file or a socket.
sed 's|//.*||' lib/yaml.slop >"$work/code"
check "the library reaches no file, socket, process or C" sh -c "! grep -nE '(^|[^A-Za-z.])(fs|env|stdin|stdout|stderr|program)\.|^extern |blocking fn' '$work/code' && [ \"\$(grep -c '^import ' '$work/code')\" = 4 ]"

# A program with `config` and no `import std/yaml` has no YAML reader in it, and says what a `.yaml` file needs.
carried build/sloppy tests/yaml/no_import.slop "$work/no_import.carries"
check "a program with only \`config\` has no YAML reader" sh -c "[ -s '$work/no_import.carries' ] && ! grep -q \"can't indent YAML\\|is here twice\" '$work/no_import.carries'"
printf 'port: 9090\n' >"$work/app.yaml"
is "and says what a \`.yaml\` file needs" "the configuration has 1 problem:
  $work/app.yaml: a YAML or TOML file is read in a program that imports \`yaml\` or \`toml\`, and this one doesn't" "$(build/sloppy run tests/yaml/no_import.slop "$work/app.yaml" 2>&1)"

# A settings file in YAML is read when the program is built, as a `.scoop` one is, so a wrong one doesn't compile.
mkdir -p "$work/built/config"
cat >"$work/built/a.slop" <<'EOF'
import std/config
import std/yaml

type Pool = { max: int = 10, wait: Duration = Duration.seconds(5) }
type App = { port: int = 8080, url: string, version: string = "", pool: Pool = Pool {} }

fn main(): Result<void> {
  let app = try config.load<App>("config/app.yaml", profiles: [])
  print("${app.port} ${app.pool.max} ${app.url} ${app.version} ${yaml.write(.Null)}")
  return Ok()
}
EOF
printf 'prot: 9090\npool:\n  max: many\nversion: 1.10\n' >"$work/built/config/app.yaml"
printf 'pool:\n  wait: soon\n' >"$work/built/config/app.prod.yaml"
build/sloppy check "$work/built/a.slop" >"$work/checked" 2>&1
code=$?
if [ "$code" -eq 1 ] && grep -q "config/app.yaml:1:1: error: prot: there's no such setting" "$work/checked" && grep -q "config/app.yaml:3:8: error: pool.max: this has to be a whole number, and it's text" "$work/checked" && grep -q "config/app.prod.yaml:2:9: error: pool.wait: this isn't a duration" "$work/checked" && [ "$(grep -c ' error: ' "$work/checked")" = 3 ]; then
    pass "a settings file in YAML that's wrong doesn't compile, and each mistake is said in its file"
else
    fail "a wrong settings file in YAML, with exit code $code"
    head -30 "$work/checked"
fi
printf 'port: 9090\nurl: postgres://localhost/shop\npool:\n  max: 12\nversion: 1.10\n' >"$work/built/config/app.yaml"
rm "$work/built/config/app.prod.yaml"
is "and a right one is read when the program runs" "9090 12 postgres://localhost/shop 1.10 null" "$(cd "$work/built" && "$root/build/sloppy" run a.slop 2>&1)"

if [ "${1:-}" = "--cross" ]; then
    timeout -k 5 120 "$work/conform" rewrite tests/yaml/conformance.tsv tests/yaml/docs/* >"$work/rewritten.tsv" 2>"$work/err" || fail "writing every case again"
    module=${YAML_NODE_MODULE:-../site/node_modules/yaml}
    if ! command -v node >/dev/null || [ ! -f "$module/dist/index.js" ]; then
        echo "SKIPPED --cross with Node: there's no node, or no \`yaml\` package at $module (YAML_NODE_MODULE names another)"
    else
        check "Node's yaml reads what's read here as the same documents, and refuses what's refused: $(node tests/yaml/cross.mjs "$module" tests/yaml/conformance.tsv "$work/said" tests/yaml/docs/* | tail -1)" node tests/yaml/cross.mjs "$module" tests/yaml/conformance.tsv "$work/said" tests/yaml/docs/*
        check "and reads what's written here as it was: $(node tests/yaml/cross.mjs "$module" "$work/rewritten.tsv" "$work/said" | tail -1)" node tests/yaml/cross.mjs "$module" "$work/rewritten.tsv" "$work/said"
    fi
    if ! command -v ruby >/dev/null || ! ruby -e 'require "psych"' 2>/dev/null; then
        echo "SKIPPED --cross with psych: there's no ruby with psych"
    else
        # deployment.yaml and workflow.yaml are left out: to YAML 1.1 the first's `note: no` is false and the second's key `on` is true.
        check "psych reads what's read here as the same documents, but for what YAML 1.1 has differently: $(ruby tests/yaml/cross.rb tests/yaml/conformance.tsv "$work/said" tests/yaml/docs/compose.yaml tests/yaml/docs/openapi.yaml | tail -1)" ruby tests/yaml/cross.rb tests/yaml/conformance.tsv "$work/said" tests/yaml/docs/compose.yaml tests/yaml/docs/openapi.yaml
        check "and reads what's written here as it was, those two as well: $(ruby tests/yaml/cross.rb "$work/rewritten.tsv" "$work/said" | tail -1)" ruby tests/yaml/cross.rb "$work/rewritten.tsv" "$work/said"
    fi
fi

if [ "${1:-}" = "--speed" ]; then
    build/sloppy build --release -o "$work/speed" tests/yaml/speed.slop || exit 1
    "$work/speed" make "$work/manifests.yaml" 5 || exit 1
    kilobytes=$(($(wc -c <"$work/manifests.yaml") / 1000))
    timed() { # what to call it, then a command
        local what=$1 started ms
        shift
        started=$(date +%s%N)
        nice -n 19 "$@" >"$work/said" || fail "$what"
        ms=$((($(date +%s%N) - started) / 1000000))
        echo "$what: $kilobytes kB in $ms ms, which is $((kilobytes / (ms + 1))) MB/s, and it said: $(cat "$work/said")"
    }
    echo "load average: $(cut -d' ' -f1-3 /proc/loadavg)"
    timed "wc -l" wc -l "$work/manifests.yaml"
    timed "values" "$work/speed" parse "$work/manifests.yaml"
    timed "a type" "$work/speed" decode "$work/manifests.yaml"
    timed "values, written again" "$work/speed" write "$work/manifests.yaml"
    rm -f "$work/manifests.yaml"
fi

if [ "$failures" -gt 0 ]; then
    echo "FAILED tests/yaml: $failures"
    exit 1
fi
echo "ok tests/yaml"
