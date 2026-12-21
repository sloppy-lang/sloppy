#!/usr/bin/env bash
# The playground's Run, without a browser: every sample in src/samples built as the page builds it, through C (`emit-c`) and through LLVM IR
# (`emit-ll`, Run's other route), with wasi-sdk's clang in place of the page's and the page's own objects (objects.sh), and run under Node by
# the page's own src/program.ts (run.mjs), with JavaScript Promise Integration for tasks and the page's broker for a file of tests. A sample
# that `emit-ll` writes has to print what it prints through C, both streams and the exit code, or else what the native compiler's
# `sloppy run` or `sloppy test` prints, and how many print what the native one does is counted too. What `emit-ll` refuses, Run says it
# can't build, in the compiler's words, so it's counted and not failed.
#
#   site/tests/page/test.sh              every sample
#   site/tests/page/test.sh NAME...      only these, as src/samples/NAME.slop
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
[ ${#names[@]} -gt 0 ] || for f in "$site"/src/samples/*.slop; do names+=("$(basename "$f" .slop)"); done
alike=0 native_too=0 righter=0 refused=0 neither=0
for name in "${names[@]}"; do
    sample=$site/src/samples/$name.slop
    dir=$work/samples/$name
    mkdir -p "$dir/src" "$dir/home"
    cp "$sample" "$dir/src/"
    beside=()
    if [ -d "$site/src/samples/$name.files" ]; then
        cp -r "$site/src/samples/$name.files"/. "$dir/src/"
        beside=(--beside "$site/src/samples/$name.files")
    fi
    case $name in
    *_test) native=(test) c=(emit-c --tests) ll=(emit-ll --c-sigs "$work/objects/c-sigs.ll" --tests) ;;
    *) native=(run) c=(emit-c) ll=(emit-ll --c-sigs "$work/objects/c-sigs.ll") ;;
    esac
    # A route: built as the page builds it, then run as the page runs it. Nothing is said if it didn't compile or link.
    page() { # ROUTE SOURCE
        "$site/tests/page/build.sh" "$sdk" "$work/objects" "$2" "$dir/$1.wasm" >"$dir/$1.build" 2>&1 || return 1
        (cd "$dir/home" && node --no-warnings "$site/tests/page/run.mjs" "$dir/$1.wasm" "${beside[@]}" >"$dir/$1.out" 2>&1 </dev/null; echo $? >"$dir/$1.exit")
    }
    if ! (cd "$dir/src" && "$sloppy" "${ll[@]}" "$name.slop" >"$dir/ll.ll" 2>"$dir/ll.err"); then
        if grep -q -e unsupported -e "isn't available in a build for WebAssembly" "$dir/ll.err"; then refused=$((refused + 1)); else neither=$((neither + 1)); fi
        continue
    fi
    if ! page ll "$dir/ll.ll"; then
        fail "src/samples/$name.slop: its IR didn't link: $(grep -m 2 error "$dir/ll.build" | cut -c1-300)"
        continue
    fi
    (cd "$dir/src" && "$sloppy" "${c[@]}" "$name.slop" >"$dir/c.c" 2>/dev/null) && page c "$dir/c.c" || { echo "C failed" >"$dir/c.out"; echo 1 >"$dir/c.exit"; }
    (cd "$dir/src" && env -i HOME="$dir/home" TMPDIR="$dir/home" PATH=/usr/bin:/bin "$sloppy" "${native[@]}" "$name.slop" >"$dir/native.out" 2>&1 </dev/null
        echo $? >"$dir/native.exit")
    as_native=false
    cmp -s "$dir/native.out" "$dir/ll.out" && cmp -s "$dir/native.exit" "$dir/ll.exit" && as_native=true
    if ! cmp -s "$dir/c.out" "$dir/ll.out" || ! cmp -s "$dir/c.exit" "$dir/ll.exit"; then
        if $as_native; then
            righter=$((righter + 1))
            continue
        fi
        fail "src/samples/$name.slop: through IR it ended with $(cat "$dir/ll.exit") and through C with $(cat "$dir/c.exit"), and printed $(diff "$dir/c.out" "$dir/ll.out" | head -4 | tr '\n' ' ' | cut -c1-300)"
        continue
    fi
    alike=$((alike + 1))
    $as_native && native_too=$((native_too + 1))
done
[ "$failures" -gt 0 ] || pass "through IR and through C alike for $alike samples, $native_too of them as natively, and through IR as natively where C isn't for $righter; $refused refused by emit-ll, which Run says it can't build, and $neither stopped by the compiler either way"
finish_tests
