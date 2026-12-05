#!/usr/bin/env bash
# Builds tests/fake_wayland.c into the given directory, for gallery's and goobar's test.sh. Needs the compiler's directory for its protocol file.
set -eu
out=$1
compiler=$2
source=$(cd "$(dirname "$0")" && pwd)/fake_wayland.c
mkdir -p "$out"
protocols=$(pkg-config --variable=pkgdatadir wayland-protocols)
wayland-scanner server-header "$compiler/lib/wlr-layer-shell-unstable-v1.xml" "$out/wlr-layer-shell-server.h"
wayland-scanner private-code "$compiler/lib/wlr-layer-shell-unstable-v1.xml" "$out/layer-shell.c"
wayland-scanner server-header "$protocols/stable/viewporter/viewporter.xml" "$out/viewporter-server.h"
wayland-scanner private-code "$protocols/stable/viewporter/viewporter.xml" "$out/viewporter.c"
wayland-scanner server-header "$protocols/stable/xdg-shell/xdg-shell.xml" "$out/xdg-shell-server.h"
wayland-scanner private-code "$protocols/stable/xdg-shell/xdg-shell.xml" "$out/xdg-shell.c"
# shellcheck disable=SC2046
${SLOPPY_CC:-clang} -std=gnu11 -w -g -O1 -I"$out" -o "$out/fake_wayland" "$source" "$out/layer-shell.c" "$out/viewporter.c" "$out/xdg-shell.c" $(pkg-config --cflags --libs wayland-server xkbcommon)
