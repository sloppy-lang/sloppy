# Gooey through SDL's real Wayland backend, on real wl_pointer and wl_keyboard events from tests/fake_wayland.c, on its own socket in the
# work directory. This proves that SDL hands those events over and Gooey routes them, not what Hyprland sends. test.sh sources this.
if ! pkg-config --exists wayland-server xkbcommon wayland-protocols; then
    skip "real events: the fake compositor needs libwayland-server, xkbcommon and wayland-protocols"
    return 0
fi
wl=$work/wl
"$here/tests/build_fake_wayland.sh" "$wl" "$compiler" || exit 1
mkdir -p "$wl/run"
chmod 700 "$wl/run"
cd "$wl/run" || exit 1 # libwayland wants XDG_RUNTIME_DIR absolute, and /proc/self/cwd keeps the socket's path short however deep this is

begin() { # starts a compositor to talk to on 3 and 4, and to ask with `say`
    rm -f "$wl/in" "$wl/back" "$wl/run/"*
    mkfifo "$wl/in" "$wl/back"
    env -i SLOPPY_TEST_MARK="${SLOPPY_TEST_MARK:-}" XDG_RUNTIME_DIR=/proc/self/cwd "$wl/fake_wayland" < "$wl/in" > "$wl/back" 2> "$wl/compositor.err" &
    compositor=$!
    exec 3> "$wl/in" 4< "$wl/back"
    say output DP-1
}

say() {
    printf '%s\n' "$*" >&3
    IFS= read -r -t 5 reply <&4 || reply="no answer"
    case "$reply" in ok|made=*) ;; *) fail "$scenario: the compositor said to \"$*\": $reply" ;; esac
}

run() { # the environment, then the program. It gets nothing else, so this is its only compositor.
    local settings=()
    while [[ $1 == *=* ]]; do settings+=("$1"); shift; done
    env -i SLOPPY_TEST_MARK="${SLOPPY_TEST_MARK:-}" HOME=/nonexistent PATH="$here/tests/bin:/usr/bin" XDG_RUNTIME_DIR=/proc/self/cwd WAYLAND_DISPLAY=fake-wayland SLOPPY_CHECK_LEAKS=1 GOOEY_REPORT=1 "${settings[@]}" "$@" > "$wl/out" 2>&1 &
    program=$!
}

finish() { # the program must have stayed alive through all that, and stop when told
    if kill -0 "$program" 2>/dev/null; then
        kill -TERM "$program"
        wait "$program"
        [ $? = 0 ] || { fail "$scenario: exit $? when told to stop:"; tail -5 "$wl/out"; }
    else
        wait "$program"
        fail "$scenario: it ended early, exit $?:"
        tail -5 "$wl/out"
    fi
    say exit
    wait "$compositor"
    exec 3>&- 4<&-
}

waiting_for() { # a surface's name and a state it must reach
    local i
    for i in $(seq 1 100); do
        say q "$1"
        case "$reply" in *"$2"*) return 0 ;; esac
        sleep 0.05
    done
    fail "$scenario: $1 never came to $2: $reply"
    return 1
}

printed() { # something it must print, soon
    local i
    for i in $(seq 1 100); do
        grep -qxF -- "$1" "$wl/out" && return 0
        sleep 0.05
    done
    fail "$scenario: it never printed \"$1\":"
    tail -5 "$wl/out"
    return 1
}

not_printed() {
    sleep 0.15
    if grep -qF -- "$1" "$wl/out"; then fail "$scenario: it printed \"$1\""; fi
}

shown() { waiting_for "$1" "mapped=1"; }
what_it_said() { grep -v -e '^event ' -e '^GOOEY' "$wl/out"; }
cpu_ms() { # on-CPU time of a process, all its threads
    local total=0 file value
    for file in /proc/"$1"/task/*/schedstat; do
        read -r value _ < "$file" 2>/dev/null && total=$((total + value))
    done
    echo $((total / 1000000))
}
idle() { # it mustn't use more than a tenth of a core while nothing's happening
    local before after
    before=$(cpu_ms "$program")
    sleep 0.5
    after=$(cpu_ms "$program")
    [ $((after - before)) -lt 50 ] && pass "$scenario: idle, $((after - before)) ms of CPU in half a second" || fail "$scenario: $((after - before)) ms of CPU in half a second"
}
ok() { [ "$failures" = "$failures_before" ] && pass "$scenario"; }
scenario() { scenario=$1; failures_before=$failures; begin; }

# Each surface hears what's on it, and only that.
scenario routing
run "$work/gallery" --audio --calendar
shown bar; shown audio; shown calendar
say enter audio 140 58 \; down
printed "volume 50"
say up \; leave
say enter calendar 271 31 \; down
say up \; leave
printed "month 2"
say enter bar 47 16 \; down
say up
printed "workspace 2"
[ "$(what_it_said)" = "volume 50
month 2
workspace 2" ] || { fail "routing: it said:"; what_it_said; }
finish; ok

# A press on nothing: on the clear surface under a popup and on a transparent part of one, but not on a panel's opaque part.
scenario scrim_dismisses
run "$work/gallery" --calendar
shown calendar; shown gooey-scrim
say enter gooey-scrim 5 5 \; down
printed "calendar closed"
waiting_for calendar alive=0; waiting_for gooey-scrim alive=0
waiting_for bar alive=1
finish; ok

# The newest scrim is on the output made last, which isn't the popup's.
scenario scrim_on_another_output
say output DP-2
run "$work/gallery" --calendar
shown calendar; shown gooey-scrim
waiting_for gooey-scrim alive=2
say enter gooey-scrim 5 5 \; down
printed "calendar closed"
waiting_for gooey-scrim alive=0
finish; ok

scenario transparent_dismisses
run "$work/gallery" --launcher
shown launcher
say enter launcher 340 100 \; down
say up
not_printed "launcher closed"
say move 340 410 \; down
printed "launcher closed"
finish; ok

# Hyprland 0.56.2 gives a surface with an exclusive keyboard the pointer wherever it is, in mouseMoveUnified and when it maps, so a press outside
# reaches that surface itself, with coordinates beyond it, and a scrim never hears it. SDL moves those coordinates to the edge the pointer crossed,
# so whichever pixel that is used to decide. Here the launcher is opaque where it's crossed.
scenario press_beyond_the_edge
run "$work/gallery" --launcher
shown launcher
say enter launcher 340 100 \; move -100 100
say move -300 500
say down
printed "launcher closed"
finish; ok

# The same when it maps with the pointer already beyond it, so it was never inside.
scenario press_beyond_the_edge_from_the_start
run "$work/gallery" --launcher
shown launcher
say enter launcher 340 -20
say down
printed "launcher closed"
finish; ok

# Inside again, the edge is the surface's own.
scenario press_back_on_the_edge
run "$work/gallery" --launcher
shown launcher
say enter launcher 340 100 \; move -100 100
say move 0 101
say down
say up
not_printed "launcher closed"
# With nothing to dismiss, returning to the exact spot it left is only a return.
say enter bar 47 16
say leave
say enter bar 47 16
say down
say up
printed "workspace 2"
finish; ok

# It's outside, so it doesn't also press what's on the edge, and the next press inside still works.
scenario press_beyond_what_can_be_pressed
run "$work/limits" --pressable
shown pressable
say enter pressable 50 20 \; move -100 20
say down
printed "outside"
not_printed "pressed"
say up
say move 50 21
say down
printed "pressed"
finish; ok

# Released off the surface, in the same batch as the pointer leaving: it stays where it was dragged. It used to see the pointer at -1 and jump to the start.
scenario slider_release_outside
run "$work/gallery" --audio
shown audio
say enter audio 140 58 \; down
printed "volume 50"
say move 900 400
printed "volume 100"
say up \; leave
not_printed "volume 0"
[ "$(what_it_said | tail -1)" = "volume 100" ] || { fail "$scenario: it said:"; what_it_said; }
finish; ok

# Down, up and down again with no frame between: two clicks, because the second press is still held.
scenario press_release_press
run "$work/gallery"
shown bar
say enter bar 47 16 \; down \; up \; down
sleep 0.15
say up
sleep 0.15
[ "$(what_it_said)" = "workspace 2
workspace 2" ] || { fail "$scenario: it said:"; what_it_said; }
finish; ok

# Keys go to the focused surface, and text comes from the keymap. Escape closes only that surface.
scenario keyboard
run "$work/gallery" --audio --launcher
shown audio; shown launcher
say focus audio \; key 33
not_printed "query"
say focus launcher \; key 33
printed "query f"
say key 23
printed "query fi"
say key 14
sleep 0.1
say key 28
printed "submit f"
say key 1
printed "launcher closed"
waiting_for audio alive=1
say focus audio \; key 1
printed "audio closed"
finish; ok

# The compositor closing a surface with nobody to tell doesn't end the program. The surface is made again after a wait, however often it's closed.
scenario closed_comes_back
run "$work/limits" --plain
shown plain
say close plain
sleep 0.3
waiting_for plain made=1
waiting_for plain made=2
shown plain
say autoclose plain \; close plain
# It waits a second before making it again, so in this time it's made once or twice more, and with no wait it would be hundreds.
sleep 1.2
say q plain
made=${reply#made=}; made=${made%% *}
[ "$made" -le 6 ] || fail "$scenario: made $made times in 1.2 s"
idle
finish; ok

# A configure or a close wakes it at once. It used to wait for its next timeout, up to a second, for either.
scenario prompt
run "$work/limits" --told
shown told
sleep 0.2
say q told
commits=${reply#*commits=}; commits=${commits%% *}
start=$EPOCHREALTIME
say configure told 1440 20
waiting_for told "commits=$((commits + 1))"
[ $(( (${EPOCHREALTIME/./} - ${start/./}) / 1000 )) -lt 500 ] || fail "$scenario: a configure of the same size took $(( (${EPOCHREALTIME/./} - ${start/./}) / 1000 )) ms"
sleep 0.2
start=$EPOCHREALTIME
say close told
printed "told"
[ $(( (${EPOCHREALTIME/./} - ${start/./}) / 1000 )) -lt 500 ] || fail "$scenario: being closed took $(( (${EPOCHREALTIME/./} - ${start/./}) / 1000 )) ms to hear"
finish; ok

# A scrim told to be 0x0 mustn't pass that on: the viewporter treats it as a protocol error that ends the connection.
scenario scrim_of_nothing
say zeroscrims
run "$work/gallery" --calendar
shown calendar; shown gooey-scrim
finish; ok

# Monitors going and coming: each surface is on its own, the last one goes, and output 0 is made again because it may be another monitor now.
scenario outputs
say output DP-2
run "$work/limits" --outputs
printed "outputs: 2, first DP-1"
shown out-0; shown out-1
say unplug DP-2
printed "outputs: 1, first DP-1"
waiting_for out-1 alive=0
waiting_for out-0 made=2
shown out-0
say output DP-3
printed "outputs: 2, first DP-1"
shown out-1
say unplug DP-1
printed "outputs: 1, first DP-3"
shown out-0
finish; ok

# Nothing to draw on until it's configured, which is no reason to spin, even if it's closed before that with someone to tell.
scenario before_configure
say hold
run "$work/limits" --plain
waiting_for plain alive=1
idle
waiting_for plain mapped=0
say release
shown plain
finish; ok

scenario closed_before_configure
say hold
run "$work/limits" --told
waiting_for told alive=1
sleep 0.1
say close told
printed "told"
idle
finish; ok

# Many interactive boxes, with one that asks where its own box is: it finds out a frame later, then stops asking for frames.
scenario many_items
run "$work/limits" --too-many-items
shown limits
sleep 0.2
idle
finish; ok

# With tasks, one asleep for a long time and the blocking pool's descriptor in the reactor, the thread watching the reactor sleeps too.
scenario tasks_idle
run "$work/tasks" --idle
shown tasks
sleep 0.2
idle
finish; ok

# The pointer moving at 1,000 Hz is drawn when the compositor says it's ready for the next picture, 30 times a second here, though the
# output's mode says 60: the compositor is listened to, not the clock. Both on a surface and on a window, whose wl_surface is SDL's.
moved() { # the program quits by itself once it has reported what moving cost
    wait "$program"
    local code=$?
    [ "$code" = 0 ] || { fail "$scenario: exit $code:"; tail -5 "$wl/out"; }
    paced "$scenario" 30 "$(cat "$wl/out")"
    say exit
    wait "$compositor"
    exec 3>&- 4<&-
}
scenario paced_by_the_compositor
say refresh 30
run GOOEY_MOTION=1000,1 "$work/limits" --pointer-surface
moved

# SDL draws a window with OpenGL, here Mesa's software renderer, and Mesa never frees what it allocates once, so LeakSanitizer is off. Sloppy's own check isn't.
scenario a_window_paced_by_the_compositor
say refresh 30
run LIBGL_ALWAYS_SOFTWARE=1 MESA_SHADER_CACHE_DISABLE=true ASAN_OPTIONS=detect_leaks=0 GOOEY_MOTION=1000,1 "$work/limits" --pointer
moved

# With no surfaces it still sleeps.
scenario no_surfaces
run "$work/limits" --no-surfaces
sleep 0.5
wakes() { awk '/^voluntary_ctxt_switches/ {print $2}' "/proc/$program/status"; }
wakes_before=$(wakes)
sleep 0.5
wakes_after=$(wakes)
[ $((wakes_after - wakes_before)) -lt 50 ] || fail "$scenario: woke $((wakes_after - wakes_before)) times in half a second"
finish; ok

# A surface whose size and margins change stays the same surface, and takes the pointer only on its cards, whatever its size.
scenario stack_in_place
run "$work/limits" --stack
shown stack
waiting_for stack "size=300x60 margin=10,10,0,0 mismatched=0 input=0,0,300x60"
say enter stack 150 30 \; down
say up
printed "cards 2"
waiting_for stack "size=300x130 margin=10,20,0,0 mismatched=0 input=0,0,300x60+0,70,300x60"
say move 150 100 \; down
say up
printed "cards 1"
waiting_for stack "size=300x60 margin=10,10,0,0 mismatched=0 input=0,0,300x60"
waiting_for stack "made=1 alive=1 mapped=1"
idle
finish; ok

# With the compositor's configure held back, what's on screen stays there at its size: nothing is drawn at a size not yet agreed, and it
# doesn't spin waiting. Without the wait, the second card would be drawn at the old size, cut off, and committed.
scenario stack_waits_for_its_size
run "$work/limits" --stack
shown stack
waiting_for stack "size=300x60"
sleep 0.2
say hold
say q stack
commits=${reply#*commits=}; commits=${commits%% *}
say enter stack 150 30 \; down
say up
printed "cards 2"
idle
say q stack
held=${reply#*commits=}; held=${held%% *}
case "$reply" in *"mapped=1"*"size=300x60 margin=10,20,0,0"*) ;; *) fail "$scenario: while held: $reply" ;; esac
[ "$held" -le $((commits + 1)) ] || fail "$scenario: $((held - commits)) commits while its configure was held, where one asks for the size"
say release
waiting_for stack "size=300x130 margin=10,20,0,0 mismatched=0"
waiting_for stack "made=1 alive=1 mapped=1"
finish; ok

# The negative control: a surface's layer can't change in place, so the same press makes a new surface.
scenario stack_on_another_layer
run "$work/limits" --stack-layer
shown stack
say enter stack 150 30 \; down
say up
printed "cards 2"
waiting_for stack "made=2 alive=1 mapped=1"
waiting_for stack "size=300x130"
finish; ok

# The whole surface takes the pointer unless it says otherwise, and GOOEY_INERT still means it never does.
scenario stack_whole
run "$work/limits" --stack-whole
shown stack
waiting_for stack "size=300x60 margin=10,10,0,0 mismatched=0 input=all"
say enter stack 150 30 \; down
say up
printed "cards 2"
waiting_for stack "size=300x130 margin=10,20,0,0 mismatched=0 input=all"
finish; ok

scenario stack_inert
run GOOEY_INERT=1 "$work/limits" --stack
shown stack
waiting_for stack "input_empty=1"
say enter stack 150 30 \; down
say up
printed "cards 2"
waiting_for stack "size=300x130 margin=10,20,0,0 mismatched=0 input=none"
finish; ok

# An OSD no press lands on, which fades over frames of its own before it goes. With GOOEY_NO_MOTION, the negative control, it goes at once.
faded() { # how many frames it took, once it's gone
    local i line
    for i in $(seq 1 100); do
        line=$(grep -m1 '^faded over ' "$wl/out") && { line=${line#faded over }; echo "${line%% *}"; return 0; }
        sleep 0.05
    done
    echo -1
}
scenario osd_fades
run "$work/limits" --osd
shown osd; shown toggle
waiting_for osd "input_empty=1"
waiting_for osd "input=none"
waiting_for toggle "input=all"
say enter toggle 100 10 \; down
say up
frames=$(faded)
[ "$frames" -gt 1 ] || fail "$scenario: it faded over $frames frames"
waiting_for osd alive=0
waiting_for toggle "made=1 alive=1"
idle
finish; ok

scenario osd_without_motion
run GOOEY_NO_MOTION=1 "$work/limits" --osd
shown osd; shown toggle
say enter toggle 100 10 \; down
say up
frames=$(faded)
[ "$frames" = 0 ] || fail "$scenario: it faded over $frames frames, with nothing to ease"
waiting_for osd alive=0
finish; ok

# What makes it safe to try this on a real desktop, as the compositor sees it.
scenario inert
run GOOEY_INERT=1 "$work/gallery" --launcher
shown bar; shown launcher; shown gooey-scrim
waiting_for bar "exclusive=0 input_empty=1"
waiting_for launcher "keyboard=0 exclusive=0 input_empty=1"
waiting_for gooey-scrim "keyboard=0 exclusive=-1 input_empty=1"
finish; ok

scenario no_exclusive_alone
run GOOEY_NO_EXCLUSIVE=1 "$work/gallery" --launcher
shown bar; shown launcher
waiting_for bar "exclusive=0 input_empty=0"
waiting_for launcher "keyboard=1 exclusive=0 input_empty=0"
finish; ok

scenario not_inert
run "$work/gallery" --launcher
shown bar; shown launcher
waiting_for bar "exclusive=32 input_empty=0"
waiting_for launcher "keyboard=1 exclusive=0 input_empty=0"
finish; ok

# Flags that used to mean this now stop it starting, rather than silently losing their meaning.
out=$(env -i SLOPPY_TEST_MARK="${SLOPPY_TEST_MARK:-}" GOOEY_CLICK_THROUGH=1 PATH="$here/tests/bin:/usr/bin" "$work/gallery" 2>&1); code=$?
[ "$code" = 1 ] && grep -q "GOOEY_INERT" <<<"$out" && pass "old_flags: refused" || fail "old_flags: exit $code: $out"
cd "$work" || exit 1
