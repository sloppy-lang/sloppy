#!/usr/bin/env bash
# `import std/dbus`: tests/dbus/dbus.slop under ASan and UBSan with leak checking, and with --release, whose free lists ASan bypasses; a Gooey notification daemon
# under UiTest; and the same on the real frame loop on a fake compositor, to see what a connection costs while nothing comes and that a call wakes a frame.
# Every bus is a private `dbus-daemon` with tests/dbus/bus.conf, which has no service directories, and guard.sh has unset DBUS_SESSION_BUS_ADDRESS and the
# runtime directory, so nothing here can reach the real session or system bus.
set -u
guard_seconds=600
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
test_area="dbus"
if ! command -v dbus-daemon >/dev/null; then
    skip_all "tests/dbus: there's no dbus-daemon to run a private bus with"
fi
compiler=$PWD
here=$compiler/tests/dbus
work=$PWD/build/dbus
rm -rf "$work"
mkdir -p "$work"
export SLOPPY_CHECK_LEAKS=1 DBUS_TEST_CONF=$PWD/tests/dbus/bus.conf DBUS_TEST_WORK=$work DBUS_JUNK_BUS=$work/junk_bus
"${SLOPPY_CC:-cc}" -O1 -o "$work/junk_bus" tests/dbus/junk_bus.c || exit 1

ran() { # what to call it, then the file and `sloppy test`'s flags
    local what=$1 file=$2 code
    shift 2
    build/sloppy test "$@" "$file" >"$work/out" 2>&1
    code=$?
    if [ "$code" -eq 0 ] && grep -q ', 0 failed' "$work/out" && ! grep -q 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked ' "$work/out"; then
        pass "$what: $(tail -1 "$work/out")"
    else
        fail "$what: exit code $code"
        grep -v '^ok ' "$work/out" | sed 's/^/  | /' | tail -40
    fi
}
ran "--sanitize" tests/dbus/dbus.slop --sanitize
ran "--release" tests/dbus/dbus.slop --release
# Gooey needs SDL3, which GitHub's runners don't have, as Ubuntu 24.04 has no package of it.
if pkg-config --exists sdl3 sdl3-ttf wayland-client; then
    GOOEY_HEADLESS=1 ran "a Gooey daemon under UiTest, --sanitize" tests/dbus/ui.slop --sanitize
else
    skip "a Gooey daemon under UiTest: Gooey needs sdl3, sdl3-ttf and wayland-client, and pkg-config doesn't find them all here"
fi

carried build/sloppy tests/image/plain.slop "$work/plain.carries"
check "a program that doesn't import it has none of it" [ -s "$work/plain.carries" ] && check "not even a name" sh -c "! grep -qi 'dbus' '$work/plain.carries'"

# The real frame loop, on gallery's fake compositor. A socket's path has a limit, which /proc/self/cwd is a way around however deep the directory is.
switches() { # every thread's context switches, which is how many times it woke
    local total=0 n
    for n in $(cat /proc/"$1"/task/*/status 2>/dev/null | sed -n 's/^\(nonvoluntary\|voluntary\)_ctxt_switches:[[:space:]]*//p'); do total=$((total + n)); done
    echo "$total"
}
took() { grep -c '^took Notify' "$work/idle-out"; }
within() { # seconds, then a command to keep trying
    local until_ms=$(($(date +%s%3N) + $1 * 1000))
    shift
    until "$@"; do
        [ "$(date +%s%3N)" -lt "$until_ms" ] || return 1
        sleep 0.02
    done
}
if [ "$(uname)" != Linux ] || ! pkg-config --exists wayland-server xkbcommon wayland-protocols; then
    skip "the real frame loop: the fake compositor needs Linux, libwayland-server, xkbcommon and wayland-protocols"
elif ! pkg-config --exists sdl3 sdl3-ttf wayland-client; then
    skip "the real frame loop: Gooey needs sdl3, sdl3-ttf and wayland-client, and pkg-config doesn't find them all here"
elif ! command -v notify-send >/dev/null; then
    skip "the real frame loop: notify-send isn't installed"
else
    "$here/../../../examples/gallery/tests/build_fake_wayland.sh" "$work/wl" "$compiler" >"$work/wl.log" 2>&1 || { cat "$work/wl.log"; exit 1; }
    build/sloppy build -o "$work/idle" tests/dbus/idle.slop || exit 1
    wl=$work/wl
    mkdir -p "$wl/run" "$work/bus"
    dbus-daemon --config-file="$DBUS_TEST_CONF" --nofork --print-address --address="unix:path=$work/bus/socket" >"$work/address" &
    daemon=$!
    mkfifo "$wl/in" "$wl/back"
    (cd "$wl/run" && exec env -i SLOPPY_TEST_MARK="${SLOPPY_TEST_MARK:-}" XDG_RUNTIME_DIR=/proc/self/cwd "$wl/fake_wayland") <"$wl/in" >"$wl/back" 2>/dev/null &
    compositor=$!
    exec 7>"$wl/in" 8<"$wl/back"
    clean_up() {
        kill -TERM "${program:-}" "$compositor" "$daemon" 2>/dev/null
        wait 2>/dev/null
    }
    trap clean_up EXIT
    printf 'output DP-1\n' >&7
    IFS= read -r -t 5 _ <&8
    within 10 test -s "$work/address" || fail "the private bus didn't start"
    address=$(head -1 "$work/address")
    (cd "$wl/run" && exec env -u GOOEY_HEADLESS -u GOOEY_HEADLESS_OUTPUTS XDG_RUNTIME_DIR=/proc/self/cwd WAYLAND_DISPLAY=fake-wayland GOOEY_INERT=1 "$work/idle" "$address") >"$work/idle-out" 2>&1 &
    program=$!
    if within 20 grep -q '^ready Owner' "$work/idle-out"; then
        export DBUS_SESSION_BUS_ADDRESS=$address
        sent=$(timeout 5 notify-send -p "first" "one")
        is "notify-send gets its id back from a frame" 1 "$sent"
        within 5 test "$(took)" -ge 1 || fail "the first call was never taken"
        first=$(sed -n 's/^took Notify in frame \([0-9]*\)$/\1/p' "$work/idle-out" | head -1)
        sleep 1
        before=$(switches "$program")
        sleep 3
        after=$(switches "$program")
        woke=$((after - before))
        # Gooey's loop comes round once a second whatever it's doing, so that's 3, and the connection's tasks, the thread watching the reactor and the
        # watchdog add nothing. The watchdog used to be woken by each of those and stay up for a second of checks, which was 5 a second more.
        echo "  idle for 3 s with a connection open: $woke wakeups over all threads"
        check "nothing but Gooey's own second wakes while nothing comes ($woke wakeups in 3 s)" [ "$woke" -le 5 ]
        started=$(date +%s%N)
        sent=$(timeout 5 notify-send -p "second" "two")
        ms=$((($(date +%s%N) - started) / 1000000))
        is "the second gets its id too" 2 "$sent"
        echo "  notify-send, start to end, took $ms ms"
        within 5 test "$(took)" -ge 2 || fail "the second call was never taken"
        # notify-send asks GetServerInformation and then Notify, and each call takes a frame or so and the picture it changes another. So across the 4 s
        # of waiting there should be a call's worth of frames and no more, where a frame a second would be 4 more.
        after=$(sed -n '/^took Notify/{n;s/^took [A-Za-z]* in frame \([0-9]*\)$/\1/p;q}' "$work/idle-out")
        echo "  frames: the first Notify in frame $first, the next call after 4 s of nothing in frame $after"
        check "no frames ran while nothing came (frame $first, then $after)" [ $((after - first)) -le 5 ]
    else
        fail "the daemon didn't start"
        tail -20 "$work/idle-out"
    fi
    kill -TERM "$program" 2>/dev/null
    wait "$program" 2>/dev/null
    printf 'exit\n' >&7
    wait "$compositor" 2>/dev/null
    exec 7>&- 8<&-
    kill -TERM "$daemon" 2>/dev/null
    wait "$daemon" 2>/dev/null
    trap - EXIT
fi

if [ "$failures" -gt 0 ]; then
    echo "FAILED tests/dbus: $failures"
    exit 1
fi
echo "ok tests/dbus"
