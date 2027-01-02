#!/usr/bin/env bash
# The playground's Run, without a browser: every sample in src/samples built as the page builds it, as LLVM IR (`emit-ll`), with wasi-sdk's
# clang in place of the page's and the page's own objects (objects.sh), and run under Node by the page's own src/program.ts (run.mjs), with
# JavaScript Promise Integration for tasks and the page's broker for a file of tests. A sample that `emit-ll` writes has to print what the
# native compiler's `sloppy run` or `sloppy test` prints, both streams and the exit code, but for the few in not_as_natively, which use what a
# page hasn't got and have to say so in those words. One with a mistake in it, which some samples are to show, has to be told of it alike.
# What uses a library or a `sim test` that a page can't have, Run says it can't build, in the compiler's words, so it's counted and not failed.
# Anything else `emit-ll` can't write is a sample Run fell over, and fails. The programs beside this file are for what no sample shows, and are held to the same.
# The one in waits/ is linked with C of its own.
#
#   site/tests/page/test.sh              every sample, and the programs here
#   site/tests/page/test.sh NAME...      only these, as src/samples/NAME.slop or tests/page/NAME.slop
#
# It needs compiler/build/sloppy, a wasi-sdk at compiler/build/wasi-sdk (compiler/sql/deps.sh wasm fetches it), SQLite's source in
# compiler/build/sqlite-amalgamation-* (compiler/sql/deps.sh amalgamation, which toolchain.sh runs), a Node that has
# WebAssembly.Suspending and promising (25 or later, or one given --experimental-wasm-jspi), and src/'s @bjorn3/browser_wasi_shim in
# site/node_modules (bun install). Without any of them it's skipped, as it fetches nothing.
set -u
guard_seconds=3600
. "$(dirname "$0")/../../../compiler/tests/guard.sh"
site=$(cd "$(dirname "$0")/../.." && pwd)
compiler=$site/../compiler
sloppy=${SLOPPY:-$compiler/build/sloppy}
sdk=$compiler/build/wasi-sdk
test_area="site page"

[ -x "$sloppy" ] || skip_all "there's no compiler at $sloppy"
[ -x "$sdk/bin/clang" ] || skip_all "there's no wasi-sdk at $sdk: compiler/sql/deps.sh wasm fetches it"
[ -f "$site/node_modules/@bjorn3/browser_wasi_shim/package.json" ] || skip_all "there's no @bjorn3/browser_wasi_shim in site/node_modules: bun install"
command -v node >/dev/null || skip_all "there's no node"
node -e 'process.exit(typeof WebAssembly.Suspending === "function" && typeof WebAssembly.promising === "function" ? 0 : 1)' ||
    skip_all "this Node, $(node --version), has no JavaScript Promise Integration (WebAssembly.Suspending), which tasks need"
sqlite=$(ls -d "$compiler"/build/sqlite-amalgamation-* 2>/dev/null | tail -n 1)
[ -n "$sqlite" ] || skip_all "there's no SQLite source in compiler/build: compiler/sql/deps.sh amalgamation fetches it"

work=$site/.astro/tests/page
rm -rf "$work"
mkdir -p "$work/objects" "$work/samples"
if ! "$site/objects.sh" "$sdk" "$work/objects" "$sqlite" >"$work/objects.log" 2>&1; then
    fail "objects.sh: $(tail -3 "$work/objects.log")"
    finish_tests
fi
pass "objects.sh built the page's objects and its table"

names=("$@")
[ ${#names[@]} -gt 0 ] || for f in "$site"/src/samples/*.slop "$site"/tests/page/*.slop; do names+=("$(basename "$f" .slop)"); done
# The samples that end otherwise in a page than natively, for what a page hasn't got: what each says there, and it exits with.
not_as_natively() { # the sample
    case $1 in
    cores | cores_shared) echo "101 sloppy: WebAssembly has no threads for other cores, so \`parallel\` and \`parallelMap\` can't run there yet" ;;
    zones) echo "1 error: there's no time zone called \`Europe/Oslo\`" ;;
    zoned_sql) echo "1 error: \"there's no time zone called \`Europe/Oslo\`\"" ;;
    past_memory) printf '134 134217729 items\nunreachable' ;;
    esac
}

alike=0 lacking=0 refused=0 mistaken=0
for name in "${names[@]}"; do
    sample=$site/src/samples/$name.slop
    [ -f "$sample" ] || sample=$site/tests/page/$name.slop
    called=${sample#"$site"/}
    dir=$work/samples/$name
    mkdir -p "$dir/src" "$dir/home"
    cp "$sample" "$dir/src/"
    beside=()
    if [ -d "$site/src/samples/$name.files" ]; then
        cp -r "$site/src/samples/$name.files"/. "$dir/src/"
        beside=(--beside "$site/src/samples/$name.files")
    fi
    case $name in
    *_test) native=(test) ll=(emit-ll --c-sigs "$work/objects/c-sigs.ll" --tests) ;;
    *) native=(run) ll=(emit-ll --c-sigs "$work/objects/c-sigs.ll") ;;
    esac
    natively() {
        (cd "$dir/src" && env -i HOME="$dir/home" TMPDIR="$dir/home" PATH=/usr/bin:/bin "$sloppy" "${native[@]}" "$name.slop" >"$dir/native.out" 2>&1 </dev/null
            echo $? >"$dir/native.exit")
    }
    if ! (cd "$dir/src" && "$sloppy" "${ll[@]}" "$name.slop" >"$dir/ll.ll" 2>"$dir/ll.err"); then
        if grep -q "isn't available in a build for WebAssembly" "$dir/ll.err"; then
            refused=$((refused + 1))
            continue
        fi
        natively
        if [ "$(cat "$dir/native.exit")" != 0 ] && cmp -s "$dir/native.out" "$dir/ll.err"; then
            mistaken=$((mistaken + 1))
        else
            fail "$called: emit-ll says $(head -2 "$dir/ll.err" | tr '\n' ' ' | cut -c1-300), and natively it ended with $(cat "$dir/native.exit") and said $(head -2 "$dir/native.out" | tr '\n' ' ' | cut -c1-300)"
        fi
        continue
    fi
    # Built as the page builds it, then run as the page runs it.
    if ! "$site/tests/page/build.sh" "$sdk" "$work/objects" "$dir/ll.ll" "$dir/ll.wasm" >"$dir/ll.build" 2>&1; then
        fail "$called: its IR didn't link: $(grep -m 2 error "$dir/ll.build" | cut -c1-300)"
        continue
    fi
    (cd "$dir/home" && node --no-warnings "$site/tests/page/run.mjs" "$dir/ll.wasm" "${beside[@]}" >"$dir/ll.out" 2>&1 </dev/null; echo $? >"$dir/ll.exit")
    natively
    lacks=$(not_as_natively "$name")
    if cmp -s "$dir/native.out" "$dir/ll.out" && cmp -s "$dir/native.exit" "$dir/ll.exit"; then
        alike=$((alike + 1))
        [ -z "$lacks" ] || fail "$called: it's in not_as_natively, and it does what it does natively, so it can go from there"
    elif [ -n "$lacks" ] && [ "$(cat "$dir/ll.exit") $(cat "$dir/ll.out")" = "$lacks" ]; then
        lacking=$((lacking + 1))
    else
        fail "$called: in the page it ended with $(cat "$dir/ll.exit") and natively with $(cat "$dir/native.exit"), and printed $(diff "$dir/native.out" "$dir/ll.out" | head -4 | tr '\n' ' ' | cut -c1-300)"
    fi
done
[ "$failures" -gt 0 ] || pass "of ${#names[@]} samples and programs, $alike do in the page what they do natively, $lacking say what a page hasn't got, $refused use what a page can't have, which Run says it can't build, and $mistaken have a mistake that both say alike"

# C that waits holds up no other task here either.
if [ $# = 0 ]; then
    dir=$work/waits
    mkdir -p "$dir"
    said=$(cd "$dir" && {
        "$sloppy" emit-ll --c-sigs "$work/objects/c-sigs.ll" "$site/tests/page/waits/main.slop" >ll.ll && sed -i '1s/$/ rand/' ll.ll &&
            "$sdk/bin/clang" --target=wasm32-wasip1 -O2 "-I$work/objects" -c "$site/tests/page/waits/rand.c" -o "$work/objects/rand.o" &&
            "$site/tests/page/build.sh" "$sdk" "$work/objects" ll.ll ll.wasm && node --no-warnings "$site/tests/page/run.mjs" "$dir/ll.wasm"
    } 2>&1)
    is "C that waits holds up no other task" "another, C: 1" "$said"
fi
finish_tests
