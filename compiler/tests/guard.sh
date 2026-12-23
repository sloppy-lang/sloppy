# The first thing in a test script that starts anything, before it changes directory:
#
#     guard_seconds=600
#     . "$(dirname "$0")/../guard.sh"
#
# - Nothing it starts can find the real desktop. That includes XDG_RUNTIME_DIR, because libraries look there without being told to: `bus`, `pipewire-0`, `pulse/native`,
#   `wayland-0`, `hypr`. Ordinary settings, like SDL_VIDEODRIVER, are left as they are, since what they do to a program is worth finding out.
# - The script runs in a process group of its own, as a child of `timeout`, so it has a time limit and that goes for all of it. This copy of it waits above that.
#   Ctrl-C and SIGTERM come here and go on to the group, however deep the script is, since only the outermost has the terminal.
# - When it's over, whichever way, nothing can be left. What's left is whatever's still in the group, and whatever has SLOPPY_TEST_MARK from here in its environment,
#   which covers what moved to a group or a session of its own. It's reported and killed by number, and a script that would have passed fails. An `env -i` in a
#   script has to pass the mark on, or this can't see past it. Something that wants to stay has to be stopped by the script that started it.
# - A script's mark starts with the mark of the script that ran it, then a `/`. So it answers for what's under it, however deep, as one script dying can't hide what it left
#   from the one that ran it, and not for what that one has going alongside it, as test.sh does with the broken-code sweeps.
# - What crashes in it, as some of it's meant to, leaves no core dump. Where those go in the working directory, each is as large as the program was.
#
# `guard_script` says where the script is, if it has changed directory already.
unset WAYLAND_DISPLAY WAYLAND_SOCKET DISPLAY XAUTHORITY HYPRLAND_INSTANCE_SIGNATURE SWAYSOCK I3SOCK DBUS_SESSION_BUS_ADDRESS PULSE_SERVER PIPEWIRE_REMOTE
export XDG_RUNTIME_DIR=/nonexistent/sloppy-test-has-no-session
ulimit -S -c 0

guard_ancestors() {
    local pid=$$
    while [ -n "$pid" ] && [ "$pid" -gt 1 ]; do
        echo "$pid"
        pid=$(awk '/^PPid:/ { print $2 }' "/proc/$pid/status" 2>/dev/null)
    done
}
guard_left() { # a process group: prints the number of each process still running in it or with the mark, other than this script and what's above it
    pgrep -g "$1" 2>/dev/null
    [ -d /proc/self ] || return 0
    # All at once, as this runs ten times a second and there can be a lot running. The list is made before anything starts, so `grep` doesn't find itself.
    local self=$BASHPID ancestors file pid files=(/proc/[0-9]*/environ)
    ancestors=" $(guard_ancestors | tr '\n' ' ')"
    grep -lzxE "SLOPPY_TEST_MARK=$SLOPPY_TEST_MARK(/.*)?" "${files[@]}" 2>/dev/null | while read -r file; do
        pid=${file#/proc/}
        pid=${pid%/environ}
        [ "$pid" = "$self" ] && continue
        case $ancestors in *" $pid "*) continue ;; esac
        echo "$pid"
    done
}
# Things being stopped have as long as `timeout -k` and `sloppy test` give them, 10 s. A test of this guard that leaves something on purpose, which will never stop by
# itself, sets SLOPPY_GUARD_GRACE_TENTHS lower, as waiting all of that only shows the same thing again.
guard_grace_tenths=${SLOPPY_GUARD_GRACE_TENTHS:-100}
guard_stop_left() { # a process group, then what to call what ran in it. True if nothing was left.
    local stayed pid tries=0
    while stayed=$(guard_left "$1") && [ -n "$stayed" ] && [ "$tries" -lt "$guard_grace_tenths" ]; do
        tries=$((tries + 1))
        sleep 0.1
    done
    [ -n "$stayed" ] || return 0
    echo "FAILED $2: left these running:"
    for pid in $stayed; do
        echo "  $pid: $(tr '\0' ' ' 2>/dev/null <"/proc/$pid/cmdline" | cut -c1-150)"
        kill -KILL "$pid" 2>/dev/null
    done
    return 1
}

guard_script=${guard_script:-$0}
if [ "${SLOPPY_GUARDED:-}" != "$(realpath "$guard_script")" ]; then
    set +e # this copy has to get to the end, whatever `set -e` the script has
    SLOPPY_GUARDED=$(realpath "$guard_script")
    export SLOPPY_GUARDED
    export SLOPPY_TEST_MARK=${SLOPPY_TEST_MARK:+$SLOPPY_TEST_MARK/}$$.$(date +%s%N)

    # `timeout` puts itself in a new group, and only uses its name for that. A background job in a script has stdin closed unless it's asked for, and SIGINT and SIGQUIT
    # ignored, which `timeout` would pass on to everything under it.
    env --default-signal=INT,QUIT timeout -k 5 "$guard_seconds" bash "$guard_script" "$@" <&0 &
    guard_group=$!
    trap 'kill -TERM "$guard_group" 2>/dev/null' INT TERM HUP
    while :; do
        wait "$guard_group"
        guard_code=$?
        kill -0 "$guard_group" 2>/dev/null || break
    done
    trap - INT TERM HUP
    case $guard_code in
    124 | 137) echo "FAILED $guard_script: still going after its time limit of $guard_seconds seconds" ;;
    esac
    guard_stop_left "$guard_group" "$guard_script" || [ "$guard_code" -ne 0 ] || guard_code=1
    exit "$guard_code"
fi
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
