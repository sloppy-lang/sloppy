#!/usr/bin/env bash
# Builds the lab's programs: opt/lab/build.sh [OUT [PROGRAM...]], into build/lab unless it's told otherwise, and all of them. One that's newer than everything
# under opt/ isn't built again. Nothing a compiler ships is made of them.
#
#   lab           what there is to do with a module that a build saved (tool/)
#   lab-random    random modules, which a writer writes, held to an interpreter (random/)
#   lab-runner    runs what a writer made of one (runner/)
#
# With LAB_ARM64_CC, what links a program for ARM64, such as `zig cc -target aarch64-linux-musl`, it builds lab-runner-arm64 too, which QEMU runs.
set -euo pipefail
here=$(dirname "$(readlink -f "$0")")
out=$(readlink -m "${1:-$here/../../build/lab}")
[ $# -eq 0 ] || shift
[ $# -gt 0 ] || set -- lab lab-random lab-runner ${LAB_ARM64_CC:+lab-runner-arm64}
flags=(-o:speed -use-separate-modules) # as they're built often
mkdir -p "$out"

how="$(odin version) ${flags[*]} ${LAB_ARM64_CC:-}"
[ "$how" = "$(cat "$out/how" 2>/dev/null)" ] || rm -f "$out"/lab "$out"/lab-random "$out"/lab-runner "$out"/lab-runner-arm64
echo "$how" >"$out/how"

build() { # PROGRAM OUT
	case $1 in
	lab) odin build "$here/tool" "${flags[@]}" "-out:$2" ;;
	lab-random) odin build "$here/random" "${flags[@]}" "-out:$2" ;;
	lab-runner) odin build "$here/runner" "${flags[@]}" "-out:$2" ;;
	lab-runner-arm64)
		odin build "$here/runner" -target:linux_arm64 -build-mode:obj -o:speed "-out:$2.o" &&
			$LAB_ARM64_CC -static "$2.o" -o "$2" && rm "$2.o"
		;;
	*) echo "build.sh: there's no program $1" >&2 && return 1 ;;
	esac
}
touch "$out/began" # a program is as old as this, so that what changes while it's built isn't missed the next time
building=()
for program in "$@"; do
	[ ! -x "$out/$program" ] || [ -n "$(find "$here/.." -newer "$out/$program")" ] || continue
	{ build "$program" "$out/$program.new" && touch -r "$out/began" "$out/$program.new" && mv "$out/$program.new" "$out/$program"; } &
	building+=($!)
done
code=0
for one in "${building[@]}"; do wait "$one" || code=1; done
exit "$code"
