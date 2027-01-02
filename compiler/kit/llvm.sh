#!/usr/bin/env bash
# Puts in DIR what `KIT_LLVM=DIR kit/build.sh` and the kit's preparation need of LLVM's own release of LLVM 22 for Linux, x86-64 or
# ARM64 as this machine is, and nothing else, for CI to keep between runs: about 665 MB of the release's 14 GB.
#
#   kit/llvm.sh DIR                     fetches the release (1.9 GB, and 1.7 GB for ARM64), checks its SHA-256 and keeps the part
#   KIT_LLVM_ARCHIVE=FILE kit/llvm.sh DIR   from that archive, already fetched, checked the same
#
# What's kept: llvm-config; the static libraries of the components kit/build.sh links into llvm.so, with lld's and clang's; LLVM's, LLVM-C's, lld's
# and clang's headers; clang, with its own headers, the sanitizers' ignore lists and the compiler-rt archives prepare.py copies for ASan, UBSan and TSan.
# With DIR/bin on the PATH, that clang is the one kit/build.sh asks for, of the same version as llvm-config. It needs libz and libstdc++.
# A DIR that already holds this version, as this script keeps it, is left alone.
set -euo pipefail
VERSION=22.1.8
KEPT=2 # for when what's kept below changes
case "$(uname -s)-$(uname -m)" in
Linux-x86_64) NAME=LLVM-$VERSION-Linux-X64 ARCH=x86_64 SHA256=df0e1ecf16caf3489a272a5eea4eec9b0d82878f6477fa309504f918a0006384 ;;
Linux-aarch64) NAME=LLVM-$VERSION-Linux-ARM64 ARCH=aarch64 SHA256=805efad2bb91cb4967fa569e0881d10c0f69c04461cf671cccbae19f547acc34 ;;
*) echo "kit/llvm.sh: LLVM's release here is for Linux, x86-64 and ARM64" >&2; exit 1 ;;
esac
URL=https://github.com/llvm/llvm-project/releases/download/llvmorg-$VERSION/$NAME.tar.xz
# kit/build.sh's components, and lld's ELF driver's and clang's own.
COMPONENTS="core bitreader bitwriter linker object passes instrumentation x86 aarch64 lto dtlto option debuginfodwarf
	frontendopenmp frontendhlsl windowsdriver coverage frontenddriver"
# The parts of clang kit/build.sh links with kit/clang.cpp.
CLANG="libclangCodeGen libclangFrontend libclangDriver libclangOptions libclangSerialization libclangParse libclangSema libclangAPINotes libclangEdit
	libclangAnalysis libclangAnalysisLifetimeSafety libclangASTMatchers libclangAST libclangSupport libclangLex libclangBasic"
CLANG=$(echo $CLANG) # on one line, with one space between
RT=lib/clang/${VERSION%%.*}/lib/$ARCH-unknown-linux-gnu

dir=${1:?"kit/llvm.sh DIR: where to put LLVM $VERSION's part the kit needs"}
if [ "$(cat "$dir/VERSION" 2>/dev/null)" = "$VERSION-$KEPT" ] && [ -x "$dir/bin/llvm-config" ]; then
	echo "kit/llvm.sh: $dir has LLVM $VERSION"
	exit 0
fi
mkdir -p "$(dirname "$dir")"
work=$(mktemp -d "$(dirname "$dir")/.llvm.XXXXXX")
trap 'rm -rf "$work"' EXIT

archive=${KIT_LLVM_ARCHIVE:-}
if [ -z "$archive" ]; then
	archive=$work/$NAME.tar.xz
	curl -fsSL -o "$archive" "$URL"
fi
got=$(sha256sum "$archive" | cut -d' ' -f1)
[ "$got" = "$SHA256" ] || { echo "kit/llvm.sh: $archive isn't LLVM $VERSION's release as pinned: its SHA-256 is $got" >&2; exit 1; }

# One pass over the archive, with every static library; those the kit doesn't link go after, as llvm-config says.
tar -xJf "$archive" -C "$work" --no-same-owner --wildcards \
	"$NAME/bin/llvm-config" "$NAME/bin/clang" "$NAME/bin/clang++" "$NAME/bin/clang-${VERSION%%.*}" \
	"$NAME/lib/libLLVM*.a" "$NAME/lib/libPolly*.a" "$NAME/lib/liblld*.a" "$NAME/lib/libclang[A-Z]*.a" \
	"$NAME/include/llvm/*" "$NAME/include/llvm-c/*" "$NAME/include/lld/*" "$NAME/include/clang/*" "$NAME/include/clang-c/*" \
	"$NAME/lib/clang/${VERSION%%.*}/include/*" "$NAME/lib/clang/${VERSION%%.*}/share/*" \
	"$NAME/$RT/libclang_rt.asan*" "$NAME/$RT/libclang_rt.ubsan_standalone*" "$NAME/$RT/libclang_rt.tsan*" "$NAME/$RT/libclang_rt.builtins.a" \
	"$NAME/$RT/clang_rt.crt*"
if [ -z "${KIT_LLVM_ARCHIVE:-}" ]; then rm -f "$archive"; fi
kept=$work/$NAME
needed=$("$kept/bin/llvm-config" --link-static --libnames $COMPONENTS)
for lib in "$kept"/lib/libLLVM*.a; do
	case " $needed " in *" $(basename "$lib") "*) ;; *) rm "$lib" ;; esac
done
for lib in "$kept"/lib/libclang*.a; do
	case " $CLANG " in *" $(basename "$lib" .a) "*) ;; *) rm "$lib" ;; esac
done
# Shared compiler-rt isn't what prepare.py copies.
rm -f "$kept/$RT"/*.so
"$kept/bin/llvm-config" --link-static --libs $COMPONENTS >/dev/null
"$kept/bin/clang" --version | sed -n 1p
echo "$VERSION-$KEPT" >"$kept/VERSION"
rm -rf "$dir"
mv "$kept" "$dir"
du -sh "$dir"
