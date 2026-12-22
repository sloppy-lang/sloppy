# The kit's runtime for another machine, which `sloppy build --target` builds with. From compiler/, after guard.sh:
#
#     target_kit TRIPLE   prepares it in build/kit, or brings it up to date, with kit/build.sh. Fails where it can't, with why in $target_kit_why
#
# It takes a zig, for the target's C library: KIT_ZIG, or the `zig` on the PATH, which outside a project can need its version given, as
# src/libraries.odin's zig_cc has it. It takes some 25 seconds the first time and a second after. Where a run takes the C path (goes with the C path),
# which asks zig itself, there's nothing to prepare.
target_kit() {
    local zig=${KIT_ZIG:-} log=$PWD/build/kit-$1.log
    target_kit_why=""
    [ "${SLOPPY_BACKEND:-}" = c ] && return 0
    if [ ! -d build/kit/runtime ]; then
        target_kit_why="there's no kit in build/kit: kit/build.sh builds it"
        return 1
    fi
    if [ -z "$zig" ] && zig version >/dev/null 2>&1; then
        zig=zig
    elif [ -z "$zig" ] && zig 0.15.2 version >/dev/null 2>&1; then
        zig=$PWD/build/zig-0.15.2
        printf '#!/bin/sh\nexec zig 0.15.2 "$@"\n' >"$zig"
        chmod +x "$zig"
    elif [ -z "$zig" ]; then
        target_kit_why="there's no zig to prepare the kit's runtime for it with"
        return 1
    fi
    # Two steps can want one at once.
    if ! KIT_ZIG=$zig flock build/kit.lock kit/build.sh --target "$1" >"$log" 2>&1; then
        target_kit_why="kit/build.sh --target $1 failed: $(tail -3 "$log")"
        return 1
    fi
}
# For a script that needs it: a machine with no zig skips, and one that has it and can't prepare the runtime fails.
no_target_kit() { # what isn't checked
    case $target_kit_why in "there's no zig"*) skip "$1: $target_kit_why" ;; *) fail "$1: $target_kit_why" ;; esac
}
