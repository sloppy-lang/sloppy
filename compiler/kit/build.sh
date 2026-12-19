#!/usr/bin/env bash
# Builds the kit that `--backend native` and `--backend llvm` build programs with, into build/kit, where a compiler in build/ finds it:
#
#   native.so   the native writer, for debug builds
#   llvm.so     the LLVM writer, for `--release`, `--backend llvm`, `-g` and the sanitizers
#   runtime/    the runtime and the libraries' C, compiled for this machine, with their stamps and a manifest (prepare.py), and again
#               with the simulation in runtime/sim, for a test program with a `sim test`
#
#   kit/build.sh                    the writers and the runtime, with its ASan and TSan variants, each with the simulation too
#   kit/build.sh --no-sanitizers    without the sanitizers' variants, and `--sanitize` and `--tsan` are refused
#   KIT_OUT=DIR kit/build.sh        into DIR instead
#
# Only what changed is built again: each part keeps the SHA-256 of what it was built from. It needs, on Linux x86-64, a C++ compiler,
# clang, python3, pkg-config with libpq's headers, and for llvm.so `llvm-config` of the same LLVM version as clang. Without llvm-config,
# only `--backend native` works. A program built with the kit never starts any of these, but for a package's own C (`link "x.c"`), which
# the compiler prepares with clang on the first build that links it.
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")/.."
compiler=$PWD
out=${KIT_OUT:-$compiler/build/kit}
sanitizers=asan,tsan
for arg in "$@"; do
	case "$arg" in
	--no-sanitizers) sanitizers= ;;
	*) echo "kit/build.sh: unknown argument $arg" >&2; exit 2 ;;
	esac
done

say() { echo "kit: $*"; }
fail() { echo "kit/build.sh: $*" >&2; exit 1; }

[ "$(uname -s)-$(uname -m)" = Linux-x86_64 ] || fail "the kit is for Linux x86-64 for now, and this is $(uname -s)-$(uname -m); \`--backend c\` is the way to build here"
command -v python3 >/dev/null || fail "preparing the runtime needs python3"
command -v clang >/dev/null || fail "preparing the runtime needs clang"
cxx=${CXX:-c++}
command -v "$cxx" >/dev/null || fail "the writers need a C++ compiler: there's no $cxx (CXX says which)"
llvm_config=${LLVM_CONFIG:-llvm-config}
clang_major=$(clang -dumpversion | cut -d. -f1)
if command -v "$llvm_config" >/dev/null; then
	llvm_major=$("$llvm_config" --version | cut -d. -f1)
	# The release runtime is clang's bitcode, which only an LLVM at least as new can read: the same version keeps it simple.
	[ "$llvm_major" = "$clang_major" ] || fail "llvm-config is LLVM $llvm_major and clang is $clang_major; the runtime's bitcode needs them the same (LLVM_CONFIG says which llvm-config)"
else
	llvm_config=
	say "no llvm-config here, so no llvm.so: \`--backend llvm\`, \`--release\`, \`-g\` and the sanitizers will be refused"
fi
mkdir -p "$out"

# What a part was built from: its inputs' contents and the tools' versions. Equal to what's recorded, and the part is kept.
digest() { (for f in "$@"; do printf '%s\n' "$f"; done | sort | xargs -d '\n' sha256sum; printf '%s\n' "${extra[@]}") | sha256sum | cut -d' ' -f1; }
fresh() { [ -e "$out/$1" ] && [ -e "$out/$1.inputs" ] && [ "$(cat "$out/$1.inputs")" = "$2" ]; }

extra=("$($cxx --version | head -1)" "-std=c++17 -O3 -DNDEBUG -fPIC -shared -pthread")
native=$(digest kit/native.cpp kit/lab.h)
if fresh native.so "$native"; then
	say "native.so is up to date"
else
	say "building native.so"
	"$cxx" -std=c++17 -O3 -DNDEBUG -fPIC -shared -pthread kit/native.cpp -o "$out/.native.so.$$"
	mv -f "$out/.native.so.$$" "$out/native.so"
	echo "$native" >"$out/native.so.inputs"
fi

if [ -n "$llvm_config" ]; then
	extra=("$(clang++ --version | head -1)" "$("$llvm_config" --version) $("$llvm_config" --libdir)" "-O3 -DNDEBUG -fPIC -shared")
	llvm=$(digest kit/llvm.cpp kit/lab.h)
	if fresh llvm.so "$llvm"; then
		say "llvm.so is up to date"
	else
		say "building llvm.so"
		# shellcheck disable=SC2046 # llvm-config's answer is words
		clang++ -O3 -DNDEBUG -fPIC -shared kit/llvm.cpp $("$llvm_config" --cxxflags --ldflags --libs --system-libs) -Wl,-z,defs -o "$out/.llvm.so.$$"
		mv -f "$out/.llvm.so.$$" "$out/llvm.so"
		echo "$llvm" >"$out/llvm.so.inputs"
	fi
fi

# The runtime: everything prepare.py reads, which is the runtime's and the libraries' sources, the preludes it stamps and libpg_query.
mapfile -t inputs < <(find runtime lib -type f; ls src/prelude*.slop kit/prepare.py sql/lib/libpg_query_runtime.a)
extra=("$(clang --version | head -1)" "sanitizers=$sanitizers" "llvm=${llvm_config:+$(sha256sum "$out/llvm.so" | cut -d' ' -f1)}"
	"$(pkg-config --modversion libpq sdl3 sdl3-ttf wayland-client 2>&1 | tr '\n' ' ')")
runtime=$(digest "${inputs[@]}")
if fresh runtime "$runtime"; then
	say "runtime is up to date"
else
	say "preparing the runtime${sanitizers:+, with $sanitizers}"
	rm -rf "$out/runtime.new" "$out/runtime.old"
	python3 -B kit/prepare.py "$compiler" "$out/runtime.new" ${llvm_config:+--llvm "$out/llvm.so"} ${sanitizers:+--sanitizers "$sanitizers"}
	[ ! -e "$out/runtime" ] || mv "$out/runtime" "$out/runtime.old"
	mv "$out/runtime.new" "$out/runtime"
	rm -rf "$out/runtime.old"
	echo "$runtime" >"$out/runtime.inputs"
fi
say "ready in $out"
