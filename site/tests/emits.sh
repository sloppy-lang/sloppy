#!/usr/bin/env bash
# The compiler in a page is the one built as WebAssembly, and the site's build checks its samples with the native one. This asks both for the
# LLVM IR of every sample in src/samples (`emit-ll`, or `emit-ll --tests` for a file of tests), which is what Run asks the page's for, and that
# is held to the byte, and the same refusal from both is as good, but where the page's leaves the page a package to make, which it can't
# itself. A sample the native one writes IR for and the other stops at is one whose Run is broken in the page, as when the compiler asked for
# the heap, which WASI hasn't got, for any program with C behind it. The Site workflow runs it where it has just built both.
#
# It takes a table of what the runtime's C takes on wasm32: the one toolchain.sh put in public/toolchain, or SLOPPY_C_SIGS. The native one goes
# first and answers a program of rules where it has a kit to, and leaves the answers for the page's; where it hasn't, the page's is left the
# program of rules to run, as a page is.
#
# goes with the C path: it asks both for the C of each sample too, which Run used to compile, and they have to end the same way. The C itself
# isn't compared here: a rule that calls a function is asked while a program is built, and without the page the two write different C for a
# program with such a rule in a package it imports.
#
#   tests/emits.sh                                    with compiler/build/sloppy and compiler/build/sloppy.wasm
#   SLOPPY_WASM=/path/to/sloppy.wasm tests/emits.sh   with another, as one a workflow built
#
# It needs Node 22 for WASI. Where a workflow runs it, having no Node or no sloppy.wasm is a failure, and anywhere else it's skipped.
set -u
guard_seconds=900
. "$(dirname "$0")/../../compiler/tests/guard.sh"
site=$(cd "$(dirname "$0")/.." && pwd)
sloppy=${SLOPPY:-$site/../compiler/build/sloppy}
wasm=${SLOPPY_WASM:-$site/../compiler/build/sloppy.wasm}
run=$site/../compiler/tests/wasm/run.mjs
test_area="site emits"

missing() { # what there isn't: a failure where a workflow runs this, as it's what the workflow is for
    if [ "${GITHUB_ACTIONS:-}" = true ]; then
        fail "$1"
        finish_tests
    fi
    skip_all "$1"
}
[ -x "$sloppy" ] || missing "there's no compiler at $sloppy"
[ -f "$wasm" ] || missing "there's no compiler as WebAssembly at $wasm: compiler/build_wasm.sh builds it"
command -v node >/dev/null || missing "there's no node to run WebAssembly with"
node -e 'process.exit(Number(process.versions.node.split(".")[0]) >= 22 ? 0 : 1)' || missing "this needs Node 22 or later, and this is $(node --version)"

work=$site/.astro/tests/emits
rm -rf "$work"
mkdir -p "$work"
# The page's compiler as the page runs it: told where to leave what it can't do itself, which the page then does. See src/worker.ts.
cat >"$work/page.mjs" <<EOF
import { loadCompiler, runCompiler } from "$run";
import { resolve } from "node:path";
process.exitCode = runCompiler(loadCompiler(), process.argv.slice(2), { env: { SLOPPY_RULES_DIR: resolve(".rules") } });
EOF
same=0
asked=0
sigs=${SLOPPY_C_SIGS:-$(ls "$site"/public/toolchain/c-sigs-*.ll 2>/dev/null | head -n 1)}
[ -n "$sigs" ] || has_c_path || missing "there's no table of what the runtime's C takes on wasm32: site/toolchain.sh makes one, and SLOPPY_C_SIGS names another"
texts=0
[ -e "${SLOPPY_KIT:-$(dirname "$sloppy")/kit}/native.so" ] && kit=true || kit=false
refused=0
left=0
rules=0
for sample in "$site"/src/samples/*.slop; do
    name=$(basename "$sample" .slop)
    # A sample by itself in a directory, with the files it has beside it, as a page gives it to the compiler.
    dir=$work/$name
    mkdir -p "$dir"
    cp "$sample" "$dir/"
    [ -d "$site/src/samples/$name.files" ] && cp -r "$site/src/samples/$name.files"/. "$dir/"
    mkdir "$dir/.rules"
    # Node on one thread: 22.23 crashes with a segmentation fault, nearly every time, when V8 compiles this module's functions again on another
    # thread while they run, which 22.20 and 26 don't do. It's Node that falls over there, and not the compiler.
    #
    # goes with the C path.
    if has_c_path; then
        case $name in
        *_test) args=(emit-c --tests "$name.slop") ;;
        *) args=(emit-c "$name.slop") ;;
        esac
        (cd "$dir" && "$sloppy" "${args[@]}" >"$work/$name.native.c" 2>"$work/$name.native.err")
        native=$?
        (cd "$dir" && SLOPPY_WASM=$wasm node --single-threaded "$work/page.mjs" "${args[@]}" >"$work/$name.wasm.c" 2>"$work/$name.wasm.err")
        page=$?
        if [ "$native" = 0 ] && [ "$page" != 0 ] && ls "$dir"/.rules/*.make.slop >/dev/null 2>&1; then
            # A package that a top-level `let` names is made by a program, which the page builds and runs: the compiler left it that program.
            asked=$((asked + 1))
        elif [ "$page" -ge 128 ]; then
            fail "src/samples/$name.slop: Node itself was stopped by signal $((page - 128)) running the compiler in the page, which says nothing of the compiler: $(node --version)"
        elif [ "$native" != "$page" ]; then
            fail "src/samples/$name.slop: the native compiler ended with $native and the one in the page with $page: $(grep -m 1 . "$work/$name.wasm.err" | cut -c1-300)"
        elif [ "$native" = 0 ] && [ ! -s "$work/$name.wasm.c" ]; then
            fail "src/samples/$name.slop: the compiler in the page ended with 0 and wrote no C"
        else
            same=$((same + 1))
        fi
    fi
    [ -n "$sigs" ] || continue
    case $name in
    *_test) ll=(emit-ll --c-sigs .c-sigs.ll --tests "$name.slop") ;;
    *) ll=(emit-ll --c-sigs .c-sigs.ll "$name.slop") ;;
    esac
    cp "$sigs" "$dir/.c-sigs.ll"
    rm -rf "$dir/.rules" && mkdir "$dir/.rules"
    (cd "$dir" && SLOPPY_RULES_DIR="$dir/.rules" "$sloppy" "${ll[@]}" >"$work/$name.native.ll" 2>"$work/$name.native.ll.err")
    native=$?
    (cd "$dir" && SLOPPY_WASM=$wasm node --single-threaded "$work/page.mjs" "${ll[@]}" >"$work/$name.wasm.ll" 2>"$work/$name.wasm.ll.err")
    page=$?
    if [ "$native" = 0 ] && [ "$page" != 0 ] && ls "$dir"/.rules/*.make.slop >/dev/null 2>&1; then
        left=$((left + 1))
    elif [ "$native" = 0 ] && [ "$page" = 3 ] && ls "$dir"/.rules/*.ll >/dev/null 2>&1; then
        # Waiting for the page to run its program of rules (EMIT_LL_WAITING in src/answers.ts), which the native one answered without a kit's.
        rules=$((rules + 1))
    elif ! $kit && [ "$native" = 1 ] && [ "$page" = 3 ] && ls "$dir"/.rules/*.ll >/dev/null 2>&1 && grep -q 'has to be known to satisfy .* at compile time' "$work/$name.native.ll.err"; then
        # The same, where the native one has no kit to answer it with, and says of the value that it isn't known.
        rules=$((rules + 1))
    elif [ "$page" -ge 128 ]; then
        fail "src/samples/$name.slop: Node itself was stopped by signal $((page - 128)) running emit-ll in the page: $(node --version)"
    elif [ "$native" != "$page" ]; then
        fail "src/samples/$name.slop: emit-ll ended with $native natively and $page in the page: $(grep -m 1 . "$work/$name.wasm.ll.err" "$work/$name.native.ll.err" | cut -c1-300)"
    elif [ "$native" = 0 ] && ! cmp -s "$work/$name.native.ll" "$work/$name.wasm.ll"; then
        fail "src/samples/$name.slop: emit-ll wrote different IR natively and in the page, from byte $(cmp "$work/$name.native.ll" "$work/$name.wasm.ll" | grep -o 'byte [0-9]*')"
    elif [ "$native" = 0 ] && [ ! -s "$work/$name.wasm.ll" ]; then
        fail "src/samples/$name.slop: the compiler in the page ended with 0 and wrote no IR"
    elif [ "$native" = 0 ]; then
        texts=$((texts + 1))
    else
        refused=$((refused + 1))
    fi
done
[ "$((same + texts))" -gt 0 ] || fail "no sample was read from src/samples, so this no longer reads it"
! has_c_path || [ "$failures" -gt 0 ] || pass "the page's compiler and the native one end the same way for $same samples, and it left the page a package to make for $asked"
[ -z "$sigs" ] || [ "$failures" -gt 0 ] || pass "emit-ll wrote the same IR natively and in the page for $texts samples, and both refused $refused alike, and left the page a package to make for $left and a program of rules to run for $rules"
finish_tests
