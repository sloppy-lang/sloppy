#!/usr/bin/env bash
# Holds what rt/libc says of the C library to the C library's own headers: each layout and number, and the signature of each procedure that the package declares
# itself. The headers are this machine's, the kit's for the other Linuxes, and WASI's in build/wasi-sdk. Give it zig's lib/libc/include as ZIG_HEADERS, and it has
# glibc's for ARM64 and macOS's too.
set -euo pipefail
cd "$(dirname "$0")/../.."
kit=${SLOPPY_KIT:-build/kit} sdk=${WASI_SDK:-build/wasi-sdk} zig=${ZIG_HEADERS:-} clang=${CC:-clang}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
failed=0

# system NAME ODIN_TARGET CLANG [ARGUMENTS]
system() {
  local name=$1 target=$2 at=$work/$1
  shift 2
  local c=("$@" -std=gnu11 -w -S -emit-llvm -o - rt/libc/check.c) rt=(-no-entry-point -default-to-nil-allocator -collection:rt="$PWD/rt" -target:"$target")
  mkdir -p "$at/facts" "$at/calls" "$at/text"
  {
    printf 'package facts\n\nimport "rt:libc"\n\n'
    "${c[@]}" | sed -nE 's/^@"(\\01)?(.*)" = .* i64 (-?[0-9]+),.*/#assert(\2 == \3)/p'
  } >"$at/facts/facts.odin"
  if odin check "$at/facts" "${rt[@]}"; then
    echo "rt/libc: $(grep -c '^#assert' "$at/facts/facts.odin") layouts and numbers are the same in C for $name"
  else
    failed=1
  fi
  {
    printf 'package calls\n\nimport "rt:libc"\n\n@(export)\ncalls :: proc "c" (into: [^]rawptr) {\n'
    odin doc rt/libc -short -target:"$target" | sed -nE '/^\tprocedures$/,/^\t[a-z_]+$/s/^\t\t([a-zA-Z_0-9]+) :: .*/	into[0] = rawptr(libc.\1)/p'
    echo '}'
  } >"$at/calls/calls.odin"
  odin build "$at/calls" "${rt[@]}" -build-mode:llvm-ir -use-single-module -out:"$at/text"
  signatures <"$at/text/.ll" >"$at/odin"
  # musl takes what `ioctl` is asked as an int, which it finds in the word that glibc and macOS take.
  "${c[@]}" -DCALLS="$(sed 's/[ $].*//; s/.*/CALL(&)/' "$at/odin" | tr -d '\n')" | signatures | sed 's/^ioctl i32 i32 i32 /ioctl i32 i32 i64 /' >"$at/c"
  if diff "$at/odin" "$at/c"; then
    echo "rt/libc: $(wc -l <"$at/odin") procedures have their signatures in C for $name"
  else
    failed=1
  fi
}

# signatures takes the functions that LLVM's text refers to, by the names they're linked by and with the machine's types alone, as in `read i64 i32 ptr i64`.
signatures() {
  sed -nE 's/^declare ([^@]*)@"?(\\01_?)?([a-zA-Z_0-9$]+)"?\((.*)\)[^()]*$/\3 \1 \4/p' | awk -F '[ ,()]+' '{
    line = $1
    for (i = 2; i <= NF; i++) if ($i ~ /^(void|ptr|i[0-9]+|float|double|\.\.\.)$/) line = line " " $i
    print line
  }' | sort
}

# other TRIPLE ODIN_TARGET DIR NAME... is a system that this machine has only headers of, in folders with zig's names.
other() {
  local triple=$1 target=$2 dir=$3 name headers=()
  shift 3
  [ -d "$dir/$1" ] || return 0
  for name in "$@"; do headers+=(-isystem "$dir/$name"); done
  system "$triple" "$target" "$clang" --target="$triple" -nostdlibinc "${headers[@]}"
}

case $(uname -sm) in
"Linux x86_64") system "this machine" linux_amd64 "$clang" ;;
"Linux aarch64") system "this machine" linux_arm64 "$clang" ;;
"Darwin arm64") system "this machine" darwin_arm64 "$clang" ;;
"Darwin x86_64") system "this machine" darwin_amd64 "$clang" ;;
esac
for arch in x86_64:x86:amd64 aarch64:aarch64:arm64; do
  IFS=: read -r arch linux odin <<<"$arch"
  other "$arch-linux-musl" "linux_$odin" "$kit/$arch-linux-musl/include" "$arch-linux-musl" generic-musl "$linux-linux-any" any-linux-any
  other "$arch-linux-gnu" "linux_$odin" "$zig" "$linux-linux-gnu" generic-glibc "$linux-linux-any" any-linux-any
  other "$arch-apple-macos13" "darwin_$odin" "$zig" any-macos-any
done
[ ! -x "$sdk/bin/clang" ] || system WASI wasi_wasm32 "$sdk/bin/clang" --target=wasm32-wasip1
exit $failed
