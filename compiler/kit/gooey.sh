#!/usr/bin/env bash
# Builds what std/gooey links besides the C library, SDL, SDL_ttf, FreeType, HarfBuzz, libpng and zlib, as static ones from pinned sources, for a
# glibc TRIPLE, into build/cross/TRIPLE/gooey, and says where that is. `KIT_GOOEY=1 kit/build.sh --target TRIPLE` runs it, for a kit whose
# `--target TRIPLE` builds desktop apps, on a machine or in a container that has none of these.
#
#   kit/gooey.sh x86_64-linux-gnu        or aarch64-linux-gnu, on any Linux machine
#
# An app has all of these in it, and asks the machine it runs on for glibc and libwayland-client. SDL opens the rest of the desktop's libraries while
# it runs, Wayland's, X11's, Vulkan's and D-Bus's, and does without those that aren't there, which is why the app isn't a static one: a musl program
# can't open any. What Gooey has no use for is left out of SDL: sound, cameras, gamepads and sensors.
#
# It needs zig 0.15.2 as KIT_ZIG, or ZIG, or on the PATH; curl, cmake, ninja, nm and pkg-config; and the headers of wayland-client, wayland-cursor,
# wayland-egl, xkbcommon, libdecor-0, dbus-1, egl, gl, glesv2, x11, xcb, xext, xcursor, xi, xfixes, xrandr, xrender, xscrnsaver and xtst. Only their
# headers, which are the same for each architecture. About a minute on eight cores. What's there already is only built again when a version, zig's or
# this script changes.
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")/.."
SDL=3.4.16
SDL_SHA256=7322236cd12090c3eb40b9728be4d49c76f66ad17d04369584d4ecad5cf77c68
SDL_TTF=3.2.2
SDL_TTF_SHA256=63547d58d0185c833213885b635a2c0548201cc8f301e6587c0be1a67e1e045d
FREETYPE=2.14.3
FREETYPE_SHA256=36bc4f1cc413335368ee656c42afca65c5a3987e8768cc28cf11ba775e785a5f
HARFBUZZ=14.4.0
HARFBUZZ_SHA256=2357ed966c6ced7bfa720b0640c0231065af01158fbea215093ffa15aed44371
LIBPNG=1.6.50
LIBPNG_SHA256=71158e53cfdf2877bc99bcab33641d78df3f48e6e0daad030afe9cb8c031aa46
ZLIB=1.3.1
ZLIB_SHA256=9a93b2b7dfdac77ceba5a558a580e74667dd6fede4585b91eefb60f03b72df23

triple=${1:?"kit/gooey.sh TRIPLE: x86_64-linux-gnu or aarch64-linux-gnu"}
case "$triple" in
x86_64-linux-gnu | aarch64-linux-gnu) arch=${triple%%-*} ;;
*) echo "kit/gooey.sh: $triple isn't x86_64-linux-gnu or aarch64-linux-gnu" >&2; exit 1 ;;
esac
zig=${KIT_ZIG:-${ZIG:-zig}}
zig_version=$("$zig" version) || { echo "kit/gooey.sh: there's no working zig. KIT_ZIG names it, or ZIG" >&2; exit 1; }
for tool in curl cmake ninja nm pkg-config; do
	command -v "$tool" >/dev/null || { echo "kit/gooey.sh: it needs $tool" >&2; exit 1; }
done
desktop=(wayland-client wayland-cursor wayland-egl xkbcommon libdecor-0 dbus-1 egl gl glesv2 x11 xcb xext xcursor xi xfixes xrandr xrender xscrnsaver xtst)
pkg-config --exists "${desktop[@]}" || { echo "kit/gooey.sh: it needs the headers of these, as pkg-config names them: ${desktop[*]}" >&2; exit 1; }

out=$PWD/build/cross/$triple/gooey
tag="$(sha256sum <kit/gooey.sh | cut -d' ' -f1) zig $zig_version"
if [ "$(cat "$out/.tag" 2>/dev/null)" = "$tag" ]; then
	echo "$out"
	exit 0
fi
mkdir -p "build/cross/$triple"
work=$(mktemp -d "$PWD/build/cross/$triple/.gooey.XXXXXX")
trap 'rm -rf "${work:?}"' EXIT
jobs=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)
new=$work/new
mkdir -p "$new"/{lib,include,licenses} "$work"/{bin,desktop/include,desktop/lib,desktop/pc}
# Each function in a section of its own, so a program holds only what it reaches. zig checks for undefined behavior where it isn't told not to.
flags="-O2 -g0 -ffunction-sections -fdata-sections -fstack-protector-strong -fno-sanitize=undefined"
export SOURCE_DATE_EPOCH=1767225600
# For KIT_GLIBC in src/backend_kit_target.odin.
for tool in cc c++; do printf '#!/bin/sh\nexec "%s" %s -target %s.2.31 "$@"\n' "$zig" "$tool" "$triple" >"$work/bin/$tool"; done
for tool in ar ranlib; do printf '#!/bin/sh\nexec "%s" %s "$@"\n' "$zig" "$tool" >"$work/bin/$tool"; done
chmod +x "$work"/bin/*

fetch() { # a name, a URL, its SHA-256, and another URL with the same file if there's one: unpacked into $work/NAME
	local got url ok=
	# A server can be away for a moment.
	for url in "$2" ${4:+"$4"}; do
		if curl -fsSL --retry 5 --retry-connrefused -o "$work/$1.tar" "$url"; then ok=1; break; fi
		echo "kit/gooey.sh: couldn't fetch $url" >&2
	done
	[ -n "$ok" ] || exit 1
	got=$(sha256sum "$work/$1.tar" | cut -d' ' -f1)
	[ "$got" = "$3" ] || { echo "kit/gooey.sh: $2 isn't what was pinned: its SHA-256 is $got" >&2; exit 1; }
	mkdir "$work/$1"
	tar -xf "$work/$1.tar" -C "$work/$1" --strip-components=1
}
compile() { # a directory of C, what else to compile it with, `--`, and its files without `.c`: all at once, into this directory
	local from=$1 with=() pids=() pid
	shift
	while [ "$1" != -- ]; do with+=("$1"); shift; done
	shift
	# shellcheck disable=SC2086 # they're words
	for file in "$@"; do "$work/bin/cc" $flags -w "${with[@]}" -c "$from/$file.c" -o "$file.o" & pids+=($!); done
	for pid in "${pids[@]}"; do wait "$pid"; done
}

# The desktop's headers alone, so nothing else of this machine's is found, and each library's name with nothing in it, which is all SDL's build reads of
# one it opens while a program runs.
desktop_headers() {
	local include package name header
	for package in "${desktop[@]}"; do
		include=$(pkg-config --variable=includedir "$package")
		sed -E "s#^includedir=.*#includedir=$work/desktop/include#; s#^libdir=.*#libdir=$work/desktop/lib#; s#-I\\\$\{libdir\}/dbus-1.0/include##; /^Requires.private/d" \
			"$(pkg-config --variable=pcfiledir "$package")/$package.pc" >"$work/desktop/pc/$package.pc"
	done
	for name in X11 xcb xkbcommon EGL KHR GL GLES2 GLES3 libdecor-0; do [ ! -e "$include/$name" ] || ln -s "$include/$name" "$work/desktop/include/$name"; done
	for header in "$include"/wayland-*.h; do ln -s "$header" "$work/desktop/include/"; done
	mkdir "$work/desktop/include/dbus-1.0"
	ln -s "$include/dbus-1.0/dbus" "$work/desktop/include/dbus-1.0/dbus"
	cp "$(pkg-config --cflags-only-I dbus-1 | tr ' ' '\n' | sed -n 's/^-I//p' | while read -r dir; do ls "$dir/dbus/dbus-arch-deps.h" 2>/dev/null || true; done | head -1)" "$work/desktop/include/"
	mkdir "$work/desktop/include/dbus-1.0/arch" && mkdir "$work/desktop/include/dbus-1.0/arch/dbus"
	mv "$work/desktop/include/dbus-arch-deps.h" "$work/desktop/include/dbus-1.0/arch/dbus/"
	sed -i "s#^Cflags:.*#& -I$work/desktop/include/dbus-1.0/arch#" "$work/desktop/pc/dbus-1.pc"
	echo >"$work/none.c"
	for name in X11.so.6 Xext.so.6 Xcursor.so.1 Xi.so.6 Xfixes.so.3 Xrandr.so.2 Xss.so.1 Xtst.so.6 wayland-client.so.0 wayland-cursor.so.0 wayland-egl.so.1 \
		xkbcommon.so.0 decor-0.so.0 dbus-1.so.3 EGL.so.1; do
		"$work/bin/cc" -shared -nostdlib "-Wl,-soname,lib$name" "$work/none.c" -o "$work/desktop/lib/lib$name"
		ln -s "lib$name" "$work/desktop/lib/lib${name%%.so.*}.so"
	done
	# What Gooey calls of Wayland itself is in the desktop's libwayland-client, so SDL and it have the same one. A program is linked with this, which has
	# only the names that are in it.
	nm -D --defined-only "$(pkg-config --variable=libdir wayland-client)/libwayland-client.so.0" |
		awk '$2 == "T" { print "void " $3 "(void) {}" } $2 ~ /[BDR]/ { print "char " $3 "[24];" }' | sort -u >"$work/wayland.c"
	"$work/bin/cc" -w -shared -nostdlib -Wl,-soname,libwayland-client.so.0 -Wl,--strip-all "$work/wayland.c" -o "$new/lib/libwayland-client.so"
	cp "$include"/wayland-{client,client-core,client-protocol,util,version}.h "$new/include/"
}

cat >"$work/zig.cmake" <<END
set(CMAKE_SYSTEM_NAME Linux)
set(CMAKE_SYSTEM_PROCESSOR $arch)
set(CMAKE_C_COMPILER $work/bin/cc)
set(CMAKE_CXX_COMPILER $work/bin/c++)
set(CMAKE_AR $work/bin/ar)
set(CMAKE_RANLIB $work/bin/ranlib)
set(CMAKE_FIND_ROOT_PATH $work/desktop)
set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)
END
built() { # a source directory, then what else cmake takes
	local from=$1
	shift
	cmake -S "$from" -B "$from-build" -G Ninja -DCMAKE_TOOLCHAIN_FILE="$work/zig.cmake" -DCMAKE_BUILD_TYPE=None -DCMAKE_C_FLAGS="$flags" -DCMAKE_INSTALL_PREFIX="$new" "$@"
	cmake --build "$from-build" -j"$jobs"
	cmake --install "$from-build"
}

sdl() {
	fetch sdl "https://github.com/libsdl-org/SDL/releases/download/release-$SDL/SDL3-$SDL.tar.gz" "$SDL_SHA256"
	desktop_headers
	local off=()
	for part in SHARED TEST_LIBRARY AUDIO JOYSTICK HAPTIC HIDAPI SENSOR CAMERA POWER TRAY KMSDRM LIBUDEV LIBURING FRIBIDI LIBTHAI IBUS CCACHE; do off+=("-DSDL_$part=OFF"); done
	export PKG_CONFIG_LIBDIR=$work/desktop/pc PKG_CONFIG_PATH=
	built "$work/sdl" -DX11_INCLUDEDIR="$work/desktop/include" -DSDL_STATIC=ON -DSDL_DEPS_SHARED=ON "${off[@]}"
	# It builds without what it doesn't find, so what an app needs is asked for here.
	for has in SDL_VIDEO_DRIVER_WAYLAND_DYNAMIC SDL_VIDEO_DRIVER_WAYLAND_DYNAMIC_XKBCOMMON SDL_VIDEO_DRIVER_X11_DYNAMIC SDL_VIDEO_DRIVER_X11_XRANDR SDL_VIDEO_DRIVER_X11_XCURSOR SDL_VIDEO_VULKAN HAVE_DBUS_DBUS_H; do
		grep -rqE "^#define $has " "$work/sdl-build" --include=SDL_build_config.h || { echo "SDL was built without $has"; exit 1; }
	done
	cp "$work/sdl/LICENSE.txt" "$new/licenses/SDL.txt"
}
# FreeType hints a ligature's glyph only with HarfBuzz to tell it which that is, and HarfBuzz reads a font with FreeType: each is built with the other's headers.
fonts() {
	fetch zlib "https://github.com/madler/zlib/releases/download/v$ZLIB/zlib-$ZLIB.tar.gz" "$ZLIB_SHA256"
	fetch libpng "https://github.com/pnggroup/libpng/archive/refs/tags/v$LIBPNG.tar.gz" "$LIBPNG_SHA256"
	fetch freetype "https://download.savannah.gnu.org/releases/freetype/freetype-$FREETYPE.tar.xz" "$FREETYPE_SHA256" \
		"https://downloads.sourceforge.net/project/freetype/freetype2/$FREETYPE/freetype-$FREETYPE.tar.xz"
	fetch harfbuzz "https://github.com/harfbuzz/harfbuzz/releases/download/$HARFBUZZ/harfbuzz-$HARFBUZZ.tar.xz" "$HARFBUZZ_SHA256"
	mkdir "$work/own" "$work/own/z" "$work/own/png"
	cp "$work"/zlib/{zlib,zconf}.h "$work"/libpng/{png,pngconf}.h "$work/own/"
	cp "$work/libpng/scripts/pnglibconf.h.prebuilt" "$work/own/pnglibconf.h"
	(cd "$work/own/z" && compile "$work/zlib" -- adler32 crc32 deflate inffast inflate inftrees trees zutil && "$work/bin/ar" rcs "$new/lib/libz.a" ./*.o)
	(cd "$work/own/png" && compile "$work/libpng" -DPNG_INTEL_SSE_OPT=0 -DPNG_ARM_NEON_OPT=0 "-I$work/own" -- png pngerror pngget pngmem pngpread pngread pngrio pngrtran pngrutil \
		pngset pngtrans pngwio pngwrite pngwtran pngwutil && "$work/bin/ar" rcs "$new/lib/libpng16.a" ./*.o)
	# shellcheck disable=SC2086 # they're words
	"$work/bin/c++" $flags -w -std=c++17 -fno-exceptions -fno-rtti -fno-threadsafe-statics -DHAVE_PTHREAD=1 -DHAVE_FREETYPE=1 "-I$work/freetype/include" \
		-c "$work/harfbuzz/src/harfbuzz.cc" -o "$work/own/harfbuzz.o"
	"$work/bin/ar" rcs "$new/lib/libharfbuzz.a" "$work/own/harfbuzz.o"
	mkdir "$new/include/harfbuzz"
	cp "$work"/harfbuzz/src/hb*.h "$new/include/harfbuzz/"
	built "$work/freetype" -DBUILD_SHARED_LIBS=OFF -DFT_DISABLE_BZIP2=ON -DFT_DISABLE_BROTLI=ON -DFT_DYNAMIC_HARFBUZZ=OFF \
		-DFT_REQUIRE_HARFBUZZ=ON -DHarfBuzz_LIBRARY="$new/lib/libharfbuzz.a" -DHarfBuzz_INCLUDE_DIR="$new/include/harfbuzz" \
		-DFT_REQUIRE_PNG=ON -DPNG_LIBRARY="$new/lib/libpng16.a" -DPNG_PNG_INCLUDE_DIR="$work/own" -DFT_REQUIRE_ZLIB=ON -DZLIB_LIBRARY="$new/lib/libz.a" -DZLIB_INCLUDE_DIR="$work/own"
	cp "$work/zlib/LICENSE" "$new/licenses/zlib.txt"
	cp "$work/libpng/LICENSE" "$new/licenses/libpng.txt"
	cp "$work/freetype/docs/FTL.TXT" "$new/licenses/FreeType.txt"
	cp "$work/harfbuzz/COPYING" "$new/licenses/HarfBuzz.txt"
}
sdl_ttf() {
	fetch ttf "https://github.com/libsdl-org/SDL_ttf/releases/download/release-$SDL_TTF/SDL3_ttf-$SDL_TTF.tar.gz" "$SDL_TTF_SHA256"
	mkdir "$work/own/ttf"
	(cd "$work/own/ttf" && compile "$work/ttf/src" -DTTF_USE_HARFBUZZ=1 -DBUILD_SDL "-I$work/ttf/include" "-I$work/ttf/src" "-I$new/include" "-I$new/include/freetype2" "-I$new/include/harfbuzz" \
		-- SDL_hashtable SDL_hashtable_ttf SDL_gpu_textengine SDL_renderer_textengine SDL_surface_textengine SDL_ttf)
	# With what it needs of the others in it, as a program names it alone, here as where it's a shared library.
	"$work/bin/ar" qcsL "$new/lib/libSDL3_ttf.a" "$work"/own/ttf/*.o "$new"/lib/lib{freetype,harfbuzz,png16,z}.a
	rm "$new"/lib/lib{freetype,harfbuzz,png16,z}.a
	cp -r "$work/ttf/include/SDL3_ttf" "$new/include/"
	cp "$work/ttf/LICENSE.txt" "$new/licenses/SDL_ttf.txt"
}
part() { # what to run, with its output kept for where it fails
	# In the background, since `set -e` does nothing for what's to the left of a `||`.
	(set -e; "$1") >"$work/$1.log" 2>&1 &
	wait $! || { tail -30 "$work/$1.log" >&2; echo "kit/gooey.sh: building $1 for $triple failed, as above" >&2; return 1; }
}
part sdl & sdl=$!
part fonts & fonts=$!
wait "$sdl" || { wait "$fonts" || true; exit 1; }
wait "$fonts"
part sdl_ttf
rm -rf "$new/lib/cmake" "$new/lib/pkgconfig" "$new/share"

echo "$tag" >"$new/.tag"
rm -rf "${out:?}"
mv "$new" "$out"
echo "built SDL $SDL, SDL_ttf $SDL_TTF, FreeType $FREETYPE and HarfBuzz $HARFBUZZ for $triple" >&2
echo "$out"
