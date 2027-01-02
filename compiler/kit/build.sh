#!/usr/bin/env bash
# Builds the kit that `--backend native` and `--backend llvm` build programs with, into build/kit, where a compiler in build/ finds it:
#
#   native.so   the native writer, for debug and release builds on x86-64
#   llvm.so     the LLVM writer, the default for `--release`, and for ARM64, `-g` and the sanitizers
#   runtime/    the runtime and PostgreSQL's driver, built for this machine, with their stamps and a manifest (prepare.py), and again
#               with the simulation in runtime/sim, for a test program with a `sim test`
#   */std/      in each of those, the C that std's packages link, which the compiler prepares as a build prepares a program's
#               (src/backend_kit_std.odin)
#
#   kit/build.sh                    the writers and the runtime, with its ASan and TSan variants, each with the simulation too
#   kit/build.sh --no-sanitizers    without the sanitizers' variants, and `--sanitize` and `--tsan` are refused
#   kit/build.sh --target TRIPLE    also the runtime for another target, x86_64 or aarch64, -linux-musl or -linux-gnu, into
#                                   TRIPLE/, with which `--target TRIPLE` builds strictly (src/backend_kit_target.odin). It needs llvm.so
#                                   for ARM64, and a zig that's already been fetched, which KIT_ZIG names (`zig` without it), for the target's C
#                                   library, headers, startup files and builtins, which it copies in: a build never starts zig. Once per
#                                   target, and kept up to date as the rest is each time it's given
#   KIT_OUT=DIR kit/build.sh        into DIR instead
#   KIT_PG_QUERY=FILE kit/build.sh  with FILE as the libpg_query a program that imports `pgparse` links: release.sh names the one it builds
#                                   the compiler for another machine with
#   KIT_LLVM=DIR kit/build.sh       a kit that can be carried to another Linux machine of this one's kind, as a release carries it: LLVM and lld from
#                                   DIR, an LLVM 22 with its static libraries (LLVM's own releases for Linux have them), linked into
#                                   llvm.so, and the kit's own ld.lld beside it, which the link recipe names with nothing else of this
#                                   machine's: a build finds the C library's and GCC's startup files where it links (src/backend_kit_link.odin)
#                                   Where DIR has clang's static libraries too, llvm.so has a clang for C in it, and clang/bin/clang starts it
#                                   (kit/clang.cpp), so preparing a package's own C needs none of the machine's. KIT_CLANG=0 leaves it out
#   KIT_LIBS=1 kit/build.sh --target TRIPLE
#                                   with static libraries for TRIPLE in its runtime, which kit/libs.sh builds from pinned sources:
#                                   OpenSSL, SQLite, libpq and libpg_query. Without, a program that links one is refused for that target
#   KIT_GOOEY=1 kit/build.sh --target TRIPLE
#                                   with std/gooey for a glibc TRIPLE, and the static SDL it links, which kit/gooey.sh builds from pinned
#                                   sources. An app built for it has SDL in it, and needs glibc 2.31 and libwayland-client where it runs
#   KIT_PORTABLE=1 kit/build.sh     a kit that can be carried to another machine that has the same LLVM's shared library and a linker, as the
#                                   Alpine image and archive have it (the Dockerfile): only the link recipe differs from a plain one's
#   SLOPPY=FILE kit/build.sh        with FILE as the compiler, built from these sources, in place of build/sloppy
#
# Only what changed is built again: each part keeps the SHA-256 of what it was built from. It needs, on Linux, the compiler, Odin (ODIN says which),
# clang, python3, pkg-config with libpq's headers, and for llvm.so clang++ and `llvm-config` of the same LLVM version as clang. Without llvm-config,
# only `--backend native` works. A program built with the kit never starts any of these, but for a package's own C (`link "x.c"`), which
# the compiler prepares with clang on the first build that links it.
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")/.."
compiler=$PWD
out=${KIT_OUT:-$compiler/build/kit}
sanitizers=asan,tsan
targets=()
while [ $# -gt 0 ]; do
	case "$1" in
	--no-sanitizers) sanitizers= ;;
	--target) [ $# -ge 2 ] || { echo "kit/build.sh: --target needs a triple" >&2; exit 2; }; targets+=("$2"); shift ;;
	*) echo "kit/build.sh: unknown argument $1" >&2; exit 2 ;;
	esac
	shift
done

say() { echo "kit: $*"; }
fail() { echo "kit/build.sh: $*" >&2; exit 1; }

machine=$(uname -s)-$(uname -m)
case "$machine" in
Linux-x86_64 | Linux-aarch64) ;;
*) fail "the kit is for Linux on x86-64 and ARM64 for now, and this is $machine: programs can't be built here yet" ;;
esac
sloppy=$(readlink -f "${SLOPPY:-build/sloppy}")
[ -x "$sloppy" ] || fail "the compiler prepares std's C, and there's none at ${SLOPPY:-build/sloppy}: build it first, as CONTRIBUTING.md says, or name one with SLOPPY"
command -v python3 >/dev/null || fail "preparing the runtime needs python3"
command -v clang >/dev/null || fail "preparing the runtime needs clang"
llvm_config=${LLVM_CONFIG:-llvm-config}
kit_llvm=${KIT_LLVM:-}
portable=${KIT_PORTABLE:+1}
if [ -n "$kit_llvm" ]; then
	kit_llvm=$(readlink -f "$kit_llvm")
	llvm_config=$kit_llvm/bin/llvm-config
	[ -x "$llvm_config" ] || fail "KIT_LLVM names $kit_llvm, which has no bin/llvm-config"
	for archive in liblldELF.a liblldCommon.a libLLVMCore.a libLLVMX86CodeGen.a libLLVMAArch64CodeGen.a; do
		[ -e "$kit_llvm/lib/$archive" ] || fail "KIT_LLVM's lib has no $archive: llvm.so links LLVM and lld statically, for x86-64 and AArch64, from an LLVM built with its static libraries, as LLVM's own release is"
	done
fi
clang_major=$(clang -dumpversion | cut -d. -f1)
if command -v "$llvm_config" >/dev/null; then
	command -v clang++ >/dev/null || fail "building llvm.so needs clang++"
	llvm_major=$("$llvm_config" --version | cut -d. -f1)
	# The release runtime is clang's bitcode, which only an LLVM at least as new can read: the same version keeps it simple.
	[ "$llvm_major" = "$clang_major" ] || fail "llvm-config is LLVM $llvm_major and clang is $clang_major; the runtime's bitcode needs them the same (LLVM_CONFIG says which llvm-config)"
else
	# The native writer writes x86-64 alone.
	[ "$machine" = Linux-x86_64 ] || fail "the kit for $machine is LLVM's writer, which needs llvm-config of clang's version, $clang_major (LLVM_CONFIG says which)"
	llvm_config=
	# Don't ship a previous build's LLVM writer or its tools with a runtime prepared without it.
	rm -rf "$out/llvm.so" "$out/llvm.so.inputs" "$out/ld.lld" "$out/ld.lld.inputs" "$out/clang"
	say "no llvm-config here, so no llvm.so: use \`--backend native --release\` for optimized builds. Full debug information, sanitizers, loops and benchmarks need LLVM."
fi
mkdir -p "$out"

# What a part was built from: its inputs' contents and the tools' versions. Equal to what's recorded, and the part is kept.
digest() { (for f in "$@"; do printf '%s\n' "$f"; done | sort | xargs -d '\n' sha256sum; printf '%s\n' "${extra[@]}") | sha256sum | cut -d' ' -f1; }
fresh() { [ -e "$out/$1" ] && [ -e "$out/$1.inputs" ] && [ "$(cat "$out/$1.inputs")" = "$2" ]; }
# The versions of this machine's libraries, as pkg-config has them.
versions() { { pkg-config --modversion "$@" 2>&1 || true; } | tr '\n' ' '; }
# What std's C in DIR's runtimes is compiled against, besides its own files and the runtime's headers, which the compiler compares. Where that's another than it was, all
# of it is prepared again.
std_against() { # DIR WHAT
	[ "$(cat "$1/std.inputs" 2>/dev/null)" != "$2" ] || return 0
	find "$1/runtime" -maxdepth 2 -type d -name std -exec rm -rf {} +
	echo "$2" >"$1/std.inputs"
}
# A runtime made again in DIR/runtime.new takes the old one's place, with what the compiler prepared of std's C for it, which it goes over below.
replace_runtime() { # DIR
	local std
	while read -r std; do
		[ ! -d "$1/runtime.new/$(dirname "$std")" ] || mv "$1/runtime/$std" "$1/runtime.new/$std"
	done < <([ ! -d "$1/runtime" ] || (cd "$1/runtime" && find . -maxdepth 2 -type d -name std))
	[ ! -e "$1/runtime" ] || mv "$1/runtime" "$1/runtime.old"
	mv "$1/runtime.new" "$1/runtime"
	rm -rf "$1/runtime.old"
}

# For a release the writer takes the optimizer's SSA directly. The compiler
# can also run those passes in the lab, before giving a module to LLVM.
if [ "$machine" != Linux-x86_64 ]; then
	rm -f "$out/native.so" "$out/native.so.inputs"
	say "no native.so: it writes x86-64, and debug builds here are LLVM's, unoptimized"
else
	odin=${ODIN:-odin}
	command -v "$odin" >/dev/null || fail "building native.so needs Odin: there's no $odin (ODIN says which)"
	native_flags=(-build-mode:shared -reloc-mode:pic -no-entry-point -o:speed -disable-assert -no-bounds-check
		-source-code-locations:filename -extra-linker-flags:-Wl,-z,defs,--version-script=kit/x86_64/exports)
	extra=("$("$odin" version)" "${native_flags[@]}")
	mapfile -t native_sources < <(find opt kit/codegen kit/elf kit/x86_64 -maxdepth 1 -name '*.odin' ! -name '*_test.odin')
	native=$(digest kit/lab.h kit/x86_64/exports "${native_sources[@]}")
	if fresh native.so "$native"; then
		say "native.so is up to date"
	else
		say "building native.so"
		# Odin names symbols after the output. Keep that name stable even
		# when two builds of the same kit overlap.
		(
			work=$(mktemp -d "$out/.native.XXXXXXXX")
			trap 'rm -rf "$work"' EXIT
			"$odin" build kit/x86_64 "${native_flags[@]}" -out:"$work/native.so"
			mv -f "$work/native.so" "$out/native.so"
		)
		echo "$native" >"$out/native.so.inputs"
	fi
fi

llvm=
if [ -n "$llvm_config" ] && [ -z "$kit_llvm" ]; then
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
	rm -rf "$out/ld.lld" "$out/ld.lld.inputs" "$out/clang" # which are llvm.so's, where it has LLVM in it
elif [ -n "$kit_llvm" ]; then
	# The writer and lld in one llvm.so, so the kit carries LLVM once (the writer knows itself by its build ID), with what LLVM asks of the system linked in too: libstdc++ and libgcc
	# statically, zstd from lib/zstd and zlib's few functions from kit/zlib.c. It then needs only libc, libm and the dynamic loader. lld's
	# ELF driver registers every target LLVM was built with, for LTO, which a build never asks of it: those other than x86-64 and AArch64
	# get empty initializers, so their code isn't linked in. ld.lld is a small program that calls lld in llvm.so beside it.
	components="core bitreader bitwriter linker object passes instrumentation x86 aarch64 lto dtlto option debuginfodwarf"
	mapfile -t zstd_sources < <(find lib/zstd -name '*.c' | sort)
	with_clang=
	[ "${KIT_CLANG:-1}" = 0 ] || [ ! -e "$kit_llvm/lib/libclangDriver.a" ] || with_clang=1
	extra=("$(clang++ --version | head -1)" "$("$llvm_config" --version) $kit_llvm" "static $components${with_clang:+ clang}")
	llvm=$(digest kit/llvm.cpp kit/lab.h kit/lld.cpp kit/lld-main.c kit/clang.cpp kit/clang-main.c kit/zlib.c "${zstd_sources[@]}" $(find lib/zstd -name '*.h'))
	if fresh llvm.so "$llvm" && fresh ld.lld "$llvm"; then
		say "llvm.so and ld.lld are up to date"
	else
		say "building llvm.so with LLVM and lld from $kit_llvm, and ld.lld"
		work=$out/.llvm-static.$$
		rm -rf "$work"
		mkdir -p "$work"
		# As prepare.py compiles lib/zstd for the runtime, hidden here too.
		zstd_flags=(-O2 -fPIC -fvisibility=hidden -DZSTDLIB_VISIBLE= -DZSTDERRORLIB_VISIBLE= -DZSTD_DISABLE_ASM -DDYNAMIC_BMI2=0 -DHUF_FORCE_DECOMPRESS_X1
			-DZSTD_FORCE_DECOMPRESS_SEQUENCES_SHORT -DZSTD_STRIP_ERROR_STRINGS -DZSTD_LEGACY_SUPPORT=0 -DZSTD_NO_TRACE)
		objects=() pids=()
		for source in "${zstd_sources[@]}"; do
			object=$work/zstd_$(echo "${source#lib/zstd/}" | tr / _).o
			clang "${zstd_flags[@]}" -c "$source" -o "$object" &
			pids+=($!) objects+=("$object")
		done
		clang -O2 -fPIC -fvisibility=hidden -c kit/zlib.c -o "$work/zlib.o" &
		pids+=($!)
		nm -u --format=just-symbols "$kit_llvm/lib/liblldELF.a" | grep '^LLVMInitialize' | grep -vE '^LLVMInitialize(X86|AArch64)' | sort -u |
			sed 's/.*/void &(void) {}/' >"$work/targets.c"
		clang -O2 -fPIC -fvisibility=hidden -c "$work/targets.c" -o "$work/targets.o" &
		pids+=($!)
		# shellcheck disable=SC2046 # llvm-config's answer is words
		clang++ -O3 -DNDEBUG -fPIC $("$llvm_config" --cxxflags) -c kit/llvm.cpp -o "$work/llvm.o" &
		pids+=($!)
		# shellcheck disable=SC2046
		clang++ -O3 -DNDEBUG -fPIC $("$llvm_config" --cxxflags) -c kit/lld.cpp -o "$work/lld.o" &
		pids+=($!)
		clang_libs=() clang_components=()
		if [ -n "$with_clang" ]; then
			# shellcheck disable=SC2046
			clang++ -O2 -DNDEBUG -fPIC $("$llvm_config" --cxxflags) -c kit/clang.cpp -o "$work/clang.o" &
			pids+=($!)
			# What clang's compiler and driver are made of: --gc-sections drops what of it C doesn't reach.
			clang_libs=("$work/clang.o" -lclangCodeGen -lclangFrontend -lclangDriver -lclangOptions -lclangSerialization -lclangParse -lclangSema
				-lclangAPINotes -lclangEdit -lclangAnalysis -lclangAnalysisLifetimeSafety -lclangASTMatchers -lclangAST -lclangSupport -lclangLex -lclangBasic)
			clang_components=(frontendopenmp frontendhlsl windowsdriver coverage frontenddriver)
			for i in "${!clang_libs[@]}"; do
				case "${clang_libs[$i]}" in -l*) [ -e "$kit_llvm/lib/lib${clang_libs[$i]#-l}.a" ] || unset "clang_libs[$i]" ;; esac
			done
		fi
		for pid in "${pids[@]}"; do wait "$pid" || fail "compiling llvm.so's parts failed, as above"; done
		# lld links faster than ld; either does.
		# Without Polly, which lld.cpp stands in for.
		# shellcheck disable=SC2046
		clang++ -shared $(command -v ld.lld >/dev/null && echo -fuse-ld=lld) -o "$work/llvm.so" "$work/llvm.o" "$work/lld.o" "$work/zlib.o" "$work/targets.o" "${objects[@]}" \
			-L"$kit_llvm/lib" -Wl,--start-group -llldELF -llldCommon "${clang_libs[@]}" $("$llvm_config" --link-static --libs $components "${clang_components[@]}" | sed 's/ -lPolly\(ISL\)\?\b//g') -Wl,--end-group \
			-static-libstdc++ -static-libgcc -Wl,--exclude-libs,ALL -Wl,--gc-sections -Wl,--strip-all -Wl,--build-id=sha1 -Wl,-z,defs -Wl,-soname,llvm.so \
			-lpthread -ldl -lm -lrt
		clang -O2 kit/lld-main.c "$work/llvm.so" -Wl,-rpath,'$ORIGIN' -Wl,--strip-all -o "$work/ld.lld"
		"$work/ld.lld" --version >/dev/null || fail "the kit's ld.lld doesn't run"
		mv -f "$work/llvm.so" "$out/llvm.so"
		mv -f "$work/ld.lld" "$out/ld.lld"
		mkdir -p "$out/licenses"
		cp "$kit_llvm/include/llvm/Support/LICENSE.TXT" "$out/licenses/LLVM.txt"
		rm -rf "$out/clang"
		if [ -n "$with_clang" ]; then
			mkdir -p "$out/clang/bin"
			clang -O2 kit/clang-main.c "$out/llvm.so" -Wl,-rpath,'$ORIGIN/../..' -Wl,--strip-all -o "$out/clang/bin/clang"
			"$out/clang/bin/clang" --version >/dev/null || fail "the kit's clang doesn't run"
		fi
		rm -rf "$work"
		echo "$llvm" >"$out/llvm.so.inputs"
		echo "$llvm" >"$out/ld.lld.inputs"
	fi
fi

# What the kit's clang reads of its own, apart from llvm.so, so that a change to which of it is kept doesn't link LLVM again.
if [ -n "${with_clang:-}" ]; then
	headers=$out/clang/lib/clang/${kit_clang_major:=$("$out/clang/bin/clang" -dumpversion | cut -d. -f1)}/include
	rm -rf "$out/clang/lib"
	mkdir -p "$headers"
	# clang's own headers, without those of other languages and of the architectures no kit is for. What's left out is listed, not what's
	# kept, as many are included only by another of them.
	from=$kit_llvm/lib/clang/$kit_clang_major/include
	(cd "$from" && find -L . -name '*.h' ! -path './*/*' -o -path './sanitizer/*' -name '*.h') |
		grep -vE '^\./(__clang_|cuda|opencl|hlsl|omp|altivec|amo|andes|riscv|sifive|hexagon|hvx|msa|s390|vec|velintrin|wasm|htm|lasx|lsx|larch|nvptx|amdgpu|spirv|gpuintrin|ppc)' |
		case "$machine" in *x86_64) grep -vE '^\./arm(_sve|_sme|_mve|_cde|_cmse|_neon_sve|intr|64intr)' ;; *) grep -vE '^\./([a-z0-9_]*mmintrin|avx|amx|sm[34]|x86|immintrin)' ;; esac |
		tar -C "$from" -chT - | tar -C "$headers" -x
	printf '#include <float.h>\n#include <limits.h>\n#include <stdatomic.h>\n#include <tgmath.h>\n%s\n' "$(case "$machine" in *x86_64) echo '#include <x86intrin.h>' ;; *) echo '#include <arm_neon.h>' ;; esac)" |
		"$out/clang/bin/clang" -x c -fsyntax-only - || fail "the kit's clang lacks headers of its own, as above"
fi

# The runtime: everything prepare.py reads, which is the runtime's sources, PostgreSQL's driver with the preludes and libraries it stamps, and libpg_query.
pg_query=${KIT_PG_QUERY:-sql/lib/libpg_query_runtime.a}
mapfile -t inputs < <(find runtime rt kit/prepare -type f ! -name '*_test.odin'; ls lib/*dynamicsql* lib/notify*.slop lib/sl_sql.h lib/sl_sqlite*.h src/prelude*.slop kit/prepare.py "$pg_query")
odin=$("${ODIN:-odin}" version) || fail "preparing the runtime needs odin"
extra=("$(clang --version | head -1)" "$odin" "sanitizers=$sanitizers" "llvm=${llvm_config:+$(sha256sum "$out/llvm.so" | cut -d' ' -f1)}"
	"lld=${kit_llvm:+$(sha256sum "$out/ld.lld" | cut -d' ' -f1)}"
	${portable:+portable} "$(versions libpq sqlite3)")
runtime=$(digest "${inputs[@]}")
if fresh runtime "$runtime"; then
	say "runtime is up to date"
else
	say "preparing the runtime${sanitizers:+, with $sanitizers}"
	rm -rf "$out/runtime.new" "$out/runtime.old"
	python3 -B kit/prepare.py "$compiler" "$out/runtime.new" ${llvm_config:+--llvm "$out/llvm.so"} ${kit_llvm:+--lld "$out/ld.lld"} ${sanitizers:+--sanitizers "$sanitizers"} \
		${portable:+--portable} ${KIT_PG_QUERY:+--pg-query "$KIT_PG_QUERY"}
	replace_runtime "$out"
	echo "$runtime" >"$out/runtime.inputs"
fi
std_against "$out" "$(versions openssl sqlite3 sdl3 sdl3-ttf wayland-client)"

# Each target's runtime, from the same sources, with the zig its C library comes from.
for target in "${targets[@]}"; do
	[ -n "$llvm_config" ] || [[ $target = x86_64-linux-* ]] || fail "a runtime for $target needs llvm.so, which needs llvm-config"
	zig=${KIT_ZIG:-zig}
	zig_version=$("$zig" version) || fail "$target's runtime needs a zig, which KIT_ZIG names, and \`$zig version\` failed"
	target_libs=
	if [ -n "${KIT_LIBS:-}" ]; then
		say "the libraries for $target"
		target_libs=$(KIT_ZIG=$zig kit/libs.sh "$target" | tail -1) || fail "$target's libraries didn't build, as above"
	fi
	target_gooey=
	if [ -n "${KIT_GOOEY:-}" ] && [[ $target = *-gnu ]]; then
		say "SDL and its fonts for $target"
		target_gooey=$(KIT_ZIG=$zig kit/gooey.sh "$target" | tail -1) || fail "Gooey's libraries for $target didn't build, as above"
	fi
	extra=("$(clang --version | head -1)" "$odin" "target=$target" ${target_libs:+"libs=$(cat "$target_libs/.tag")"} ${target_gooey:+"gooey=$(cat "$target_gooey/.tag")"} "zig=$zig_version" "llvm=${llvm_config:+$(sha256sum "$out/llvm.so" | cut -d' ' -f1)}" ${kit_llvm:+"lld=$(sha256sum "$out/ld.lld" | cut -d' ' -f1)"})
	digested=$(digest "${inputs[@]}")
	if fresh "$target/runtime" "$digested"; then
		say "$target's runtime is up to date"
	else
		say "preparing the runtime for $target"
		rm -rf "$out/$target/runtime.new" "$out/$target/runtime.old"
		python3 -B kit/prepare.py "$compiler" "$out/$target/runtime.new" --target "$target" --zig "$zig" ${llvm_config:+--llvm "$out/llvm.so"} ${kit_llvm:+--lld "$out/ld.lld"} ${target_libs:+--target-libs "$target_libs"} \
			${target_gooey:+--gooey-libs "$target_gooey"}
		replace_runtime "$out/$target"
		echo "$digested" >"$out/$target/runtime.inputs"
	fi
	std_against "$out/$target" "zig=$zig_version${target_libs:+ libs=$(cat "$target_libs/.tag")}${target_gooey:+ gooey=$(cat "$target_gooey/.tag")}"
done

say "preparing std's C"
"$sloppy" __kit "$out" "$compiler" || fail "std's C wasn't prepared, as above"
# A kit that's carried to other machines has all of it, and so has a target that was given its libraries. Otherwise only who builds a program with TLS there would hear of
# it. What one can be made without is Argon2id's, which takes OpenSSL 3.2, and Gooey's, which a static program can't have.
all_of_std() { # DIR
	local lacks
	lacks=$(awk -F'\t' '$1 == "source" { source = $2 } $1 == "lacks" && source !~ /\/(sl_crypto_argon2|gooey)\.c$/ { print source }' "$1"/runtime/std/*/manifest.txt | tr '\n' ' ')
	[ -z "$lacks" ] || fail "$1 was made without some of std's C, as above: $lacks"
}
[ -z "$kit_llvm$portable" ] || all_of_std "$out"
[ -z "${KIT_LIBS:-}" ] || for target in "${targets[@]}"; do all_of_std "$out/$target"; done

# The glibc this was built with, which the writers and what the runtime was compiled against need at least: a compiler on a machine with an
# older one says so (src/backend_kit_choose.odin), rather than the loader's or the linker's words. Build a kit to carry on the oldest to support.
if libc=$(getconf GNU_LIBC_VERSION 2>/dev/null) && [[ $libc == "glibc "* ]]; then
	[ "$(cat "$out/glibc" 2>/dev/null)" = "${libc#glibc }" ] || echo "${libc#glibc }" >"$out/glibc"
fi
say "ready in $out"
