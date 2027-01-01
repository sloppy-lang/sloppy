#!/usr/bin/env bash
# The kit's writers against lab.h. An interpreter of it (opt/lab/interpret.odin) says what each function of a module has to do, and lab-random
# loads what a writer made of it and sees whether that does the same.
#
#   tests/writers/test.sh [KIT]    the writers in build/kit, or in another kit
#
# Each .txt beside this is a module that a writer once got wrong. The start of opt/lab_text.odin says how one is written, and
# opt/lab/world.odin what a function's name says of it. After those come random modules, the same ones each time. The start of
# opt/lab/random/main.odin says how to run others, and for longer. And the quick ways that the optimizer's `lower` has through some of the runtime's
# functions are compared with those functions: opt/lab/quick_run/quick_run.odin says how.
#
# LLVM's are run for ARM64 too, where it's said how: LAB_ARM64_CC is what links a program for it, as `zig cc -target aarch64-linux-musl`, and
# LAB_ARM64_RUN what runs one, as `qemu-aarch64`.
set -u
guard_seconds=300
. "$(dirname "$0")/../guard.sh"
here=$(cd "$(dirname "$0")" && pwd)
compiler=$(cd "$here/../.." && pwd)
test_area="writers"
kit=${1:-$compiler/build/kit}
lab=$compiler/build/lab
work=$compiler/build/writer_tests

[ "$(uname -m)" = x86_64 ] || skip_all "the writers against lab.h, which has been tried only on x86-64"
arm64=()
[ -z "${LAB_ARM64_CC:-}" ] || [ -z "${LAB_ARM64_RUN:-}" ] || arm64=(--target aarch64-linux-musl --runner "$LAB_ARM64_RUN $lab/lab-runner-arm64")
rm -rf "$work"
mkdir -p "$work"
export TMPDIR=$work
"$compiler/opt/lab/build.sh" "$lab" lab lab-random lab-runner ${arm64[0]:+lab-runner-arm64} >"$work/build.txt" 2>&1 ||
    { fail "it doesn't build: $(head -20 "$work/build.txt")"; finish_tests; }

run() { # what it shows, then lab-random's options. The modules it fails on go to a folder for this check alone, as others can fail on the same ones.
    local what=$1 failed=$work/failed/$((failures + 1))
    shift
    if "$lab/lab-random" --kit "$kit" --jobs 2 --out "$failed" "$@" >"$work/said.txt" 2>&1; then pass "$what"; else fail "$what: $(cat "$work/said.txt")"; fi
}
# As our own optimizer has them written, with only LLVM's `sroa` after it. LLVM then has marks on the calls that nobody checks (mark_tails in
# kit/llvm.cpp), and what comes after `sroa` in LLVM's own release would inline some of these calls.
ours=(--ways llvm --set "LAB_LLVM_RELEASE_PIPELINE=function(sroa)" --opt)
for case in "$here"/*.txt; do
    [ -e "$case" ] || continue
    name=$(basename "$case" .txt)
    "$lab/lab" module "$case" "$work/$name.lab" 2>"$work/said.txt" || { fail "$name isn't a module: $(cat "$work/said.txt")"; continue; }
    # All of its functions are needed, as otherwise a release leaves some of them out.
    for way in native llvm0 llvm; do run "$name, by $way" --as-is --needed --ways "$way" "$work/$name.lab"; done
    for passes in read inline,lower; do run "$name, by llvm after our $passes" --as-is --needed "${ours[@]}" $passes "$work/$name.lab"; done
    [ -n "${arm64[0]:-}" ] || continue
    for way in llvm0 llvm; do run "$name, by $way for ARM64" --as-is --needed --ways "$way" "${arm64[@]}" "$work/$name.lab"; done
done
run "1,000 random modules, by native" --ways native --seeds 0-1000
run "100 random modules, by LLVM as in a debug build and as in a release" --ways llvm0,llvm --seeds 0-100
run "100 random modules, by LLVM as in a release after our optimizer" --seeds 0-100 "${ours[@]}" inline,lower
if [ -n "${arm64[0]:-}" ]; then
    run "100 random modules, by LLVM for ARM64" --ways llvm0,llvm "${arm64[@]}" --seeds 0-100
    run "100 random modules, by LLVM for ARM64 after our optimizer" "${arm64[@]}" --seeds 0-100 "${ours[@]}" inline,lower
else
    skip "LLVM's for ARM64: LAB_ARM64_CC and LAB_ARM64_RUN don't say how to build and run a program for it"
fi

# What a writer makes of the quick ways, against the runtime. A run takes seconds, and for ARM64 half a minute, so those for one machine are all run at once.
cc=$(command -v cc || command -v clang || command -v gcc) || { skip "the quick ways and the runtime: there's no C compiler, which links them"; finish_tests; }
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
    quick llvm0 "$kit/llvm.so" &
    quick llvm "$kit/llvm.so" --release &
    quick_said native llvm0 llvm
    if [ -n "${arm64[0]:-}" ]; then
        object=$work/quick_run-arm64.o link="$LAB_ARM64_CC -static" runner=$LAB_ARM64_RUN runtime=$kit/aarch64-linux-musl/runtime
        quick "llvm0 for ARM64" "$kit/llvm.so" --target aarch64-linux-musl &
        quick "llvm for ARM64" "$kit/llvm.so" --target aarch64-linux-musl --release &
        quick_said "llvm0 for ARM64" "llvm for ARM64"
    fi
else
    fail "the quick ways can't be made: $(tail -20 "$work/said.txt")"
fi
finish_tests
