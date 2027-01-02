#!/usr/bin/env bash
# The kit's writers against lab.h. An interpreter of it (opt/lab/interpret.odin) says what each function of a module has to do, and lab-random
# loads what a writer made of it and sees whether that does the same.
#
#   tests/writers/test.sh [KIT]    the writers in build/kit, or in another kit
#
# Each .txt beside this is a module that exercises the writers. The start of opt/lab_text.odin says how one is written, and
# opt/lab/world.odin what a function's name says of it. After those come random modules, the same ones each time. The start of
# opt/lab/random/main.odin says how to run others, and for longer. And the quick ways that the optimizer's `lower` has through some of the runtime's
# functions are compared with those functions: opt/lab/quick_run/quick_run.odin says how.
#
# It runs on x86-64 and ARM64, and has them write for the one it's on. The native writer has releases only for x86-64, so on ARM64 those aren't run. On x86-64,
# what's written for ARM64 is run too, where it's said how: LAB_ARM64_CC is what links a program for it, as `zig cc -target aarch64-linux-musl`, and
# LAB_ARM64_RUN what runs one, as `qemu-aarch64`.
set -u
guard_seconds=600
. "$(dirname "$0")/../guard.sh"
here=$(cd "$(dirname "$0")" && pwd)
compiler=$(cd "$here/../.." && pwd)
test_area="writers"
kit=$(realpath "${1:-$compiler/build/kit}")
lab=$compiler/build/lab
work=$compiler/build/writer_tests

case "$(uname -m)" in
x86_64) releases=true ;; # native ones
aarch64) releases=false ;;
*) skip_all "the writers against lab.h: they write for x86-64 and ARM64" ;;
esac
cc=$(command -v "${CC:-cc}" || command -v clang || command -v gcc) || skip_all "no C compiler to link the programs"
llvm=false
[ ! -e "$kit/llvm.so" ] || llvm=true
arm64=()
if [ -n "${LAB_ARM64_CC:-}" ] && [ -n "${LAB_ARM64_RUN:-}" ]; then
    arm64=(--target aarch64-linux-musl --runner "$LAB_ARM64_RUN $lab/lab-runner-arm64")
fi
rm -rf "$work"
mkdir -p "$work/plain"
export TMPDIR=$work
sanitize=()
if echo 'int main(void) { return 0; }' | clang -fsanitize=address -x c - -o "$work/asan" 2>/dev/null && "$work/asan"; then sanitize=(-sanitize:address); fi
{
    # A runtime as kit/build.sh prepares it without llvm-config.
    "$compiler/build/sloppy" __kit-runtime "$compiler" "$work/plain/runtime" &&
        "$compiler/opt/lab/build.sh" "$lab" lab lab-random lab-runner ${arm64[0]:+lab-runner-arm64} &&
        "$cc" -shared -fPIC -s -x c - -o "$work/other.so" <<<'extern long from_shared(void); long shared_hook(void) { return 1; } long callback(void) { return from_shared() + shared_hook(); }' &&
        "$cc" -c -x c - -o "$work/weak.o" <<<'__attribute__((weak)) long weak_hook(void) { return 1; } long call_hook(void) { return weak_hook(); }' &&
        "$cc" -std=c11 -O2 -Wall -Wextra -rdynamic "$here/abi.c" "$kit/native.so" -ldl -pthread -o "$work/abi" &&
        { ! $releases || odin build "$here/release.odin" -file -debug "${sanitize[@]}" "-out:$work/release"; }
} >"$work/build.txt" 2>&1 || { fail "it doesn't build: $(head -20 "$work/build.txt")"; finish_tests; }

run() { # what it shows, then lab-random's options. The modules it fails on go to a folder for this check alone, as others can fail on the same ones.
    local what=$1 failed=$work/failed/$((failures + 1))
    shift
    if "$lab/lab-random" --kit "$kit" --jobs 2 --out "$failed" "$@" >"$work/said.txt" 2>&1; then pass "$what"; else fail "$what: $(cat "$work/said.txt")"; fi
}
# As our own optimizer has them written, with only LLVM's `sroa` after it. LLVM then has marks on the calls that nobody checks (mark_tails in
# kit/llvm.cpp), and what comes after `sroa` in LLVM's own release would inline some of these calls.
ours=(--ways llvm --set "LAB_LLVM_RELEASE_PIPELINE=function(sroa)" --opt)
x64=(--way "x64=$kit/native.so:lab_emit_release" --ways x64 --set LAB_OPT_CHECK=1)
x64_parts=(--ways native-release --set LAB_OPT_CHECK=1)
(cd "$work" && LAB_OPT_CHECK=1 ./abi) && pass "native writer ABI, targets and worker startup" || fail "native writer ABI, targets or worker startup"
if $releases; then
    (cd "$work" && LAB_OPT_CHECK=1 ./release "$kit/native.so") && pass "x86-64 release inputs, targets and parts" || fail "x86-64 release inputs, targets or parts"
fi
# The two entries are in the same file. A setting for the wrong one mustn't appear to have been tried.
unused() {
    "$lab/lab-random" --kit "$kit" --out "$work/failed" --ways "$1" --set "$2" --seeds 0 >"$work/said.txt" 2>&1
    [ "$?" = 2 ] && grep -q "nothing here reads ${2%=*}" "$work/said.txt"
}
check "debug ignores release settings" unused native LAB_X64_REGS=few
check "native releases have their own passes" unused native-release LAB_OPT=read
for case in "$here"/*.txt; do
    [ -e "$case" ] || continue
    name=$(basename "$case" .txt)
    "$lab/lab" module "$case" "$work/$name.lab" 2>"$work/said.txt" || { fail "$name isn't a module: $(cat "$work/said.txt")"; continue; }
    # All of its functions are needed, as otherwise a release leaves some of them out.
    run "$name, by native" --as-is --needed --ways native "$work/$name.lab"
    if $releases; then
        run "$name, by x86-64" "${x64[@]}" --as-is --needed --inputs 1000 "$work/$name.lab"
        run "$name, by x86-64 in parts" "${x64_parts[@]}" --as-is --needed "$work/$name.lab"
    fi
    [ -z "${arm64[0]:-}" ] || run "$name, by native for ARM64" --as-is --needed --ways native "${arm64[@]}" "$work/$name.lab"
    $llvm || continue
    for way in llvm0 llvm; do run "$name, by $way" --as-is --needed --ways "$way" "$work/$name.lab"; done
    for passes in read inline,lower; do run "$name, by llvm after our $passes" --as-is --needed "${ours[@]}" "$passes" "$work/$name.lab"; done
    [ -n "${arm64[0]:-}" ] || continue
    for way in llvm0 llvm; do run "$name, by $way for ARM64" --as-is --needed --ways "$way" "${arm64[@]}" "$work/$name.lab"; done
done
run "1,000 random modules, by native" --ways native --seeds 0-1000
if $releases; then
    {
        "$lab/lab" write "$work/turns.lab" "$kit/native.so" "$work/turns.o" --release &&
            "$cc" -std=c11 -O2 "$here/turns.c" "$work/turns.o" -o "$work/turns" && "$work/turns"
    } >"$work/said.txt" 2>&1 && pass "x86-64, linked with C: $(tail -1 "$work/said.txt")" || fail "x86-64, linked with C: $(tail -20 "$work/said.txt")"
    (
        unset LAB_X64_LAYOUT LAB_X64_REGS
        LAB_OPT_CHECK=1 "$lab/lab" write "$work/sums.lab" "$kit/native.so" "$work/sums.o" --release &&
            "$cc" -std=c11 -O2 "$here/sums.c" "$work/sums.o" -o "$work/sums" && "$work/sums" || exit 1
        groups=$(objdump -d "$work/sums.o" | grep -c psadbw)
        [ "$groups" = 3 ] || { echo "expected three loops using psadbw, found $groups"; exit 1; }
    ) >"$work/said.txt" 2>&1 && pass "x86-64, three byte sums against guard pages" || fail "x86-64 byte sums: $(tail -20 "$work/said.txt")"
    run "1,000 random modules, by x86-64" "${x64[@]}" --seeds 0-1000
    run "500 random modules, by x86-64 in parts" "${x64_parts[@]}" --seeds 0-500
    run "100 with blocks in input order, by x86-64" "${x64[@]}" --set LAB_X64_LAYOUT=input --seeds 0-100
    for regs in 0 few; do
        run "100 with $regs registers, by x86-64" "${x64[@]}" --set LAB_X64_REGS="$regs" --seeds 0-100
        run "turns with $regs registers, by x86-64" "${x64[@]}" --set LAB_X64_REGS="$regs" --as-is --needed --inputs 1000 "$work/turns.lab"
    done
fi
if $llvm; then
    run "100 random modules, by LLVM as in a debug build and as in a release" --ways llvm0,llvm --seeds 0-100
    run "100 random modules, by LLVM as in a release after our optimizer" --seeds 0-100 "${ours[@]}" inline,lower
else
    skip "this kit has no llvm.so"
fi
if [ -n "${arm64[0]:-}" ]; then
    run "1,000 random modules, by native for ARM64" --ways native "${arm64[@]}" --seeds 0-1000
    if $llvm; then
        run "100 random modules, by LLVM for ARM64" --ways llvm0,llvm "${arm64[@]}" --seeds 0-100
        run "100 random modules, by LLVM for ARM64 after our optimizer" "${arm64[@]}" --seeds 0-100 "${ours[@]}" inline,lower
    fi
elif $releases; then
    skip "programs for ARM64: LAB_ARM64_CC and LAB_ARM64_RUN don't say how to build and run one"
fi

# What a writer makes of the quick ways, against the runtime. A run takes seconds, and for ARM64 half a minute, so those for one machine are all run at once.
build_quick_run() { # OBJECT [TARGET]
    odin build "$work/quick_run.odin" -file "-collection:opt=$compiler/opt" -build-mode:obj -use-single-module "-out:$1" ${2:+"-target:$2"}
}
quick() { # how it's written, by which writer, and the options of `lab write`
    local dir="$work/quick-${1// /-}" writer=$2
    shift 2
    mkdir "$dir"
    {
        "$lab/lab" write "$work/quick.lab" "$writer" "$dir/quick.o" "$@" &&
            $link "$object" "$dir/quick.o" "$runtime/runtime-release.o" -lm -pthread -o "$dir/quick_run" &&
            $runner "$dir/quick_run"
    } >"$dir/said.txt" 2>&1 && touch "$dir/fine"
}
quick_said() { # what came of each of these
    local way dir
    wait
    for way in "$@"; do
        dir="$work/quick-${way// /-}"
        if [ -e "$dir/fine" ]; then
            pass "the quick ways and the runtime, by $way: $(tail -1 "$dir/said.txt")"
        else
            fail "the quick ways and the runtime, by $way: $(tail -20 "$dir/said.txt")"
        fi
    done
}
if { "$lab/lab" quick "$work/quick.lab" "$work/quick_run.odin" && build_quick_run "$work/quick_run.o" &&
    { [ -z "${arm64[0]:-}" ] || build_quick_run "$work/quick_run-arm64.o" linux_arm64; }; } >"$work/said.txt" 2>&1; then
    object=$work/quick_run.o link=$cc runner="" runtime=$kit/runtime
    quick native "$kit/native.so" &
    ways=(native)
    if $releases; then
        quick native-release "$kit/native.so" --release &
        runtime=$work/plain/runtime quick "native-release without LLVM" "$kit/native.so" --release &
        ways+=(native-release "native-release without LLVM")
    fi
    if $llvm; then
        quick llvm0 "$kit/llvm.so" &
        quick llvm "$kit/llvm.so" --release &
        ways+=(llvm0 llvm)
    fi
    quick_said "${ways[@]}"
    if [ -n "${arm64[0]:-}" ]; then
        object=$work/quick_run-arm64.o link="$LAB_ARM64_CC -static" runner=$LAB_ARM64_RUN runtime=$kit/aarch64-linux-musl/runtime
        quick "native for ARM64" "$kit/native.so" --target aarch64-linux-musl &
        ways=("native for ARM64")
        if $llvm; then
            quick "llvm0 for ARM64" "$kit/llvm.so" --target aarch64-linux-musl &
            quick "llvm for ARM64" "$kit/llvm.so" --target aarch64-linux-musl --release &
            ways+=("llvm0 for ARM64" "llvm for ARM64")
        fi
        quick_said "${ways[@]}"
    fi
else
    fail "the quick ways can't be made: $(tail -20 "$work/said.txt")"
fi
finish_tests
