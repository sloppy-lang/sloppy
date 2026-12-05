#!/usr/bin/env bash
# What tests/guard.sh is there for, misbehaving as test.sh asks, with the time limit it asks for.
guard_seconds=${GUARDED_LIMIT:-60}
. "$(dirname "$0")/../guard.sh"
case $1 in
leaves)
    sleep 1000 &
    exit 0
    ;;
leaves-session)
    setsid sleep 1000 &
    exit 0
    ;;
fails)
    sleep 1000 &
    sleep 1000 &
    exit 3
    ;;
hangs)
    : >"$PROC_READY"
    sleep 1000
    ;;
hangs-past-sigterm)
    trap '' TERM
    : >"$PROC_READY"
    sleep 1000
    ;;
step)
    # As test.sh does: something of its own going alongside, and a step with a guard of its own coming and going.
    (until [ -e "$PROC_READY" ]; do sleep 0.01; done) &
    alongside=$!
    "$(dirname "$0")/guarded_step.sh" "$2"
    code=$?
    kill -0 "$alongside" 2>/dev/null && echo "alongside: still going"
    : >"$PROC_READY"
    wait "$alongside"
    echo "alongside: ended with $?"
    exit "$code"
    ;;
step-killed)
    # Its guard goes, and whatever's still running of it comes to this one.
    "$(dirname "$0")/guarded_step.sh" hangs &
    step=$!
    until [ -e "$PROC_READY" ]; do sleep 0.01; done
    kill -KILL "$step"
    exit 0
    ;;
signals)
    grep SigIgn /proc/self/status
    ;;
desktop)
    # What a program started here can find: the variables, and what its libraries would find with none of them set.
    env | grep -E '^(WAYLAND_DISPLAY|DISPLAY|HYPRLAND_INSTANCE_SIGNATURE|DBUS_SESSION_BUS_ADDRESS|PULSE_SERVER|PIPEWIRE_REMOTE)=' || echo "none of them"
    test ! -e "$XDG_RUNTIME_DIR" && echo "no session directory"
    echo "video driver: ${SDL_VIDEODRIVER:-}"
    timeout -k 1 3 "$PROC_GOOEY" stream
    exit 0
    ;;
esac
