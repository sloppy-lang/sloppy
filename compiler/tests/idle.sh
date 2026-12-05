# How much of a core a program takes with nothing to do. A replay doesn't show that, since it runs frames as fast as it can, so this is the frame loop a person gets.
# Sourced, and only uses what's built in and `sleep`, because PATH may be down to very little where it's used.

IDLE_MOST_PERCENT=10 # of a core, under a sanitizer. They use well under this, and a loop that has lost its wait uses a whole one.

idle_cpu_ticks() { # user and system time, of every thread, in the kernel's 100ths of a second
    local stat
    read -r stat <"/proc/$1/stat" || return 1
    stat=${stat##*) }
    # shellcheck disable=SC2086
    set -- $stat
    echo $((${12} + ${13}))
}

# A process and how long to watch it for, in seconds. Says what it used, and whether that's too much. Starting up is something to do, so
# first it has IDLE_SETTLE_SECONDS to come to a quarter of a second under the limit.
IDLE_SETTLE_SECONDS=${IDLE_SETTLE_SECONDS:-10}
check_idle() { # what it's called, the process, the seconds
    local before after percent quarters=0
    before=$(idle_cpu_ticks "$2") || {
        echo "FAILED idle: $1 isn't running"
        return 1
    }
    while :; do
        sleep 0.25
        after=$(idle_cpu_ticks "$2") || {
            echo "FAILED idle: $1 stopped"
            return 1
        }
        percent=$(((after - before) * 4))
        before=$after
        [ "$percent" -le "$IDLE_MOST_PERCENT" ] && break
        quarters=$((quarters + 1))
        if [ "$quarters" -ge $((IDLE_SETTLE_SECONDS * 4)) ]; then
            echo "FAILED idle: $1 was still taking $percent% of a core after $IDLE_SETTLE_SECONDS s"
            return 1
        fi
    done
    sleep "$3"
    after=$(idle_cpu_ticks "$2") || {
        echo "FAILED idle: $1 stopped"
        return 1
    }
    percent=$(((after - before) / $3))
    if [ "$percent" -gt "$IDLE_MOST_PERCENT" ]; then
        echo "FAILED idle: $1 took $percent% of a core in $3 s with nothing to do"
        return 1
    fi
    echo "ok idle: $1 took $percent% of a core in $3 s with nothing to do"
}

# On gallery's fake compositor, on its own socket. Takes a directory to work in, the compositor, then a name and what to run as `env` would, all by whole paths.
# A socket's path has a limit, which /proc/self/cwd is a way around however deep the directory is.
check_idle_on_compositor() {
    local wl=$1 fake=$2 name=$3 answer compositor program result=0
    shift 3
    rm -rf "$wl/run" "$wl/in" "$wl/back"
    mkdir -p "$wl/run"
    mkfifo "$wl/in" "$wl/back"
    (cd "$wl/run" && exec env -i SLOPPY_TEST_MARK="${SLOPPY_TEST_MARK:-}" XDG_RUNTIME_DIR=/proc/self/cwd "$fake") <"$wl/in" >"$wl/back" 2>/dev/null &
    compositor=$!
    exec 7>"$wl/in" 8<"$wl/back"
    printf 'output DP-1\n' >&7
    IFS= read -r -t 5 answer <&8
    (cd "$wl/run" && exec env -u GOOEY_HEADLESS -u GOOEY_HEADLESS_OUTPUTS XDG_RUNTIME_DIR=/proc/self/cwd WAYLAND_DISPLAY=fake-wayland GOOEY_INERT=1 "$@") >"$wl/out" 2>&1 &
    program=$!
    check_idle "$name" "$program" 2 || {
        result=1
        tail -5 "$wl/out"
    }
    kill -TERM "$program" 2>/dev/null
    wait "$program" 2>/dev/null
    printf 'exit\n' >&7
    wait "$compositor" 2>/dev/null
    exec 7>&- 8<&-
    return "$result"
}
