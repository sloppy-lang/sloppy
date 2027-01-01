#!/usr/bin/env bash
# Runs the gallery and the streams test through recorded input on canvases with no display, under ASan, UBSan and leak checks.
# Commands that would touch the desktop are fake ones in tests/bin. `--bless` rewrites the goldens: look at them before keeping them.
set -u
guard_seconds=900
. "$(dirname "$0")/../../compiler/tests/guard.sh"
if [ "$(uname -s)" != Linux ]; then
    skip_all "the gallery: it needs /proc, a parent's death reaching its children, a fake Wayland compositor and Linux's FreeType. examples/window/test.sh covers windows and streams"
fi
here=$(cd "$(dirname "$0")" && pwd)
compiler=$here/../../compiler
sloppy=${SLOPPY:-$compiler/build/sloppy}
work=$compiler/build/gallery-test
rm -rf "$work"
mkdir -p "$work/snapshots"
trap 'rm -rf "$work"' EXIT
bless=${1:-}

"$sloppy" build --sanitize -o "$work/gallery" "$here/gallery.slop" || exit 1
"$sloppy" build --sanitize -o "$work/streams" "$here/tests/streams.slop" || exit 1
"$sloppy" build --sanitize -o "$work/images.bin" "$here/tests/images.slop" || exit 1
"$sloppy" build --sanitize -o "$work/limits" "$here/tests/limits.slop" || exit 1
"$sloppy" build --sanitize -o "$work/tasks" "$here/tests/tasks.slop" || exit 1
"${SLOPPY_CC:-clang}" -O1 -o "$work/ink" "$here/tests/ink.c" -lSDL3 || exit 1
# A socket path is limited to about 100 bytes, and a deep checkout can pass that. /proc/self/cwd is a short name for this directory, for anything started from here.
cd "$work" || exit 1
export GOOEY_HEADLESS=1 SLOPPY_CHECK_LEAKS=1 FAKE_BIN=$here/tests/bin STREAMS_WORK=/proc/self/cwd PATH=$here/tests/bin:$PATH

# What GOOEY_MOTION reports for a second of pointer motion at 1,000 Hz: no more frames than `$2` refreshes allow, plus a few for the start and end,
# and the last position sent is the last one a frame saw. A frame per event would be nearly 2,000.
paced() {
    local what=$1 refreshes=$2 out=$3 frames seen sent
    frames=$(sed -n 's/^GOOEY motion: .* events, \([0-9]*\) frames.*/\1/p' <<<"$out")
    seen=$(sed -n 's/^GOOEY motion: .*last seen at \([0-9]*,[0-9]*\),.*/\1/p' <<<"$out")
    sent=$(sed -n 's/^GOOEY motion: .*last sent \([0-9]*,[0-9]*\)$/\1/p' <<<"$out")
    if [ -n "$frames" ] && [ "$frames" -le $((refreshes + 6)) ] && [ "$frames" -ge $((refreshes / 2)) ] && [ -n "$seen" ] && [ "$seen" = "$sent" ]; then
        pass "$what: $frames frames for $refreshes refreshes, and the last one saw the pointer where it stopped"
    else
        fail "$what: $(grep '^GOOEY motion' <<<"$out" || tail -3 <<<"$out")"
    fi
}

# Gooey through SDL's real Wayland backend goes alongside everything below, in a process of its own. What it says is shown at the end, and
# its failures are counted with these.
if [ "$bless" != "--bless" ]; then
    (
        failures=0
        . "$here/tests/wayland.sh"
        echo "$failures" > "$work/wayland.failures"
    ) > "$work/wayland.out" 2>&1 &
    wayland=$!
fi


# A replay's whole output must match, and so must every picture it takes, against its golden.
replay() {
    local name=$1
    shift
    local out code
    out=$(timeout 60 env GOOEY_REPLAY="$here/replays/$name.replay" GOOEY_SNAPSHOT_DIR="$work/snapshots" "$@" 2>&1)
    code=$?
    if [ "$code" != 0 ]; then
        fail "$name: exit $code"
        echo "$out" | tail -20
        return
    fi
    if [ "$bless" = "--bless" ]; then
        echo "$out" > "$here/replays/$name.expected"
        return
    fi
    if diff <(echo "$out") "$here/replays/$name.expected" > "$work/diff"; then
        pass "$name: its output is as expected"
    else
        fail "$name: its output is different:"
        head -30 "$work/diff"
    fi
}

replay look "$work/gallery" --calendar --audio --launcher --widgets --fonts
replay icons "$work/gallery" --icons
replay surfaces "$work/gallery"
replay buttons "$work/gallery" --widgets --sticky
replay slider "$work/gallery" --audio --widgets
replay fields "$work/gallery" --launcher --widgets
replay streams "$work/streams"
# The PNGs and the SVG, plus what can't be shown: nothing, a directory, a FIFO that would hang a read, an SVG with nothing in it, a PNG cut short, too many
# pixels to decode, an empty file, and an SVG too big to parse.
mkdir -p "$work/images"
cp "$here"/tests/images/*.png "$here"/tests/images/*.svg "$work/images/"
mkdir "$work/images/a-directory.png"
mkfifo "$work/images/fifo.png"
printf '<svg xmlns="http://www.w3.org/2000/svg"/>' > "$work/images/drawing.svg"
head -c 300 "$here/tests/images/ring.png" > "$work/images/truncated.png"
printf '\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x01\x86\xa0\x00\x01\x86\xa0\x08\x06\x00\x00\x00\x00\x00\x00\x00' > "$work/images/enormous.png"
: > "$work/images/empty.png"
# An SVG over the 1 MB limit, though its content would be fine.
{ printf '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 8 8"><rect width="8" height="8" fill="red"/><!-- '; head -c 1100000 /dev/zero | tr '\0' x; printf ' --></svg>'; } > "$work/images/huge.svg"
replay images "$work/images.bin" "$work/images"

if [ "$bless" = "--bless" ]; then
    rm -f "$here"/snapshots/*.png "$here"/snapshots/*.txt
    cp "$work"/snapshots/*.png "$work"/snapshots/*.txt "$here/snapshots/"
    echo "blessed $(ls "$here/snapshots" | wc -l) pictures"
    finish_tests
fi

# Every picture the replays took, and every tree they wrote, against its golden. This process alone renders them, so they must match byte for byte.
pictures=0
for golden in "$here"/snapshots/*.png "$here"/snapshots/*.txt; do
    name=$(basename "$golden")
    pictures=$((pictures + 1))
    cmp -s "$golden" "$work/snapshots/$name" || { fail "the picture $name is different, or wasn't taken"; different=1; }
done
[ "$pictures" -gt 0 ] || fail "no golden pictures"
extra=$(comm -13 <(ls "$here/snapshots") <(ls "$work/snapshots"))
[ -z "$extra" ] || fail "pictures with no golden: $extra"
[ -n "${different:-}" ] || pass "$pictures pictures and trees match their goldens"

# The calendar's title, in fonts nothing has opened yet: `alignY: .Baseline` needs their cap heights on the first frame, and the title is centred on its 28px row.
read -r title_top title_bottom _ _ <<<"$("$work/ink" "$work/snapshots/calendar.png" 16 5 110 45)"
read -r _ year_bottom _ _ <<<"$("$work/ink" "$work/snapshots/calendar.png" 118 5 155 45)"
[ "$title_bottom" = "$year_bottom" ] && [ $((title_top + title_bottom)) = $((15 + 42)) ] && pass "the calendar's title is on one baseline, in the middle of its row" || fail "the calendar's title is on rows $title_top-$title_bottom, and the year ends on $year_bottom"

# A flood can't stall the frame loop or fill memory, and what's left is killed.
out=$(GOOEY_REPLAY="$here/replays/flood.replay" timeout 60 "$work/streams" --flood 2>&1)
grep -qx "flood: read something: true, most in a frame: 1000" <<<"$out" && pass "flood: limited to 1000 lines a frame" || fail "flood: $out"

# However it dies, what it started goes with it.
out=$(GOOEY_REPLAY="$here/replays/die.replay" timeout 60 "$work/streams" --die 2>&1)
code=$?
[ "$code" = 9 ] || fail "die: exit $code: $out"
pid=$(cat "$work/die.pid")
for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
if kill -0 "$pid" 2>/dev/null; then
    fail "die: process $pid outlived the program"
    kill -9 "$pid"
else
    pass "die: what it started went with it"
fi

# Checks exactly what a run prints, and its exit code.
one() {
    local what=$1 want=$2
    shift 2
    local out code
    out=$(timeout 30 "$@" 2>&1)
    code=$?
    if [ "$code" = 0 ] && [ "$out" = "$want" ]; then pass "$what"; else fail "$what: exit $code:"; tail -8 <<<"$out"; fi
}

gone_by_now() { # a pid in a file, given a second to go
    for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$(cat "$1")" 2>/dev/null || return 0; sleep 0.1; done
    return 1
}

waits=$work/waits
mkdir -p "$waits"
# Each of these quits once what it ran is done, which takes real time, so they wait in real time, for at most 10 s. Waiting 2,000 frames ended too soon in
# a fast build, where a frame costs next to nothing.
printf 'wait 10s\n' > "$waits/long.replay"
printf 'settle\nwait 10s\n' > "$waits/settle.replay"

# Everything written arrives, though the queue was full when the command finished.
out=$(GOOEY_REPLAY="$waits/settle.replay" timeout 60 "$work/streams" --all-lines 2>&1)
grep -qx "all lines: 170000, exit 0" <<<"$out" && grep -qx "last so far: 170000" <<<"$out" && pass "all_lines: a full queue doesn't lose what's in the pipe" || fail "all_lines: $(tail -3 <<<"$out")"

# Read as fast as it's written, memory stays around the limit and doesn't grow for as long as that goes on.
printf 'wait 300\n' > "$waits/flood.replay"
out=$(ASAN_OPTIONS=quarantine_size_mb=4 GOOEY_REPLAY="$waits/flood.replay" timeout 120 "$work/streams" --long-flood 2>&1) # ASan otherwise keeps what's freed, up to 256 MB
mb=$(sed -n 's/^flood, megabytes in use: //p' <<<"$out")
[ -n "$mb" ] && [ "$mb" -lt 100 ] && pass "long_flood: $mb MB, read as fast as it's written" || fail "long_flood: ${mb:-$out} MB"

# 400,000 lines through `take`, which must not copy all of them for each line. When it did, that took 7 s of CPU without a sanitizer.
started=$SECONDS
one take_lots "took 400000 lines, exit 0" env GOOEY_REPLAY="$waits/long.replay" "$work/streams" --take-lots
[ $((SECONDS - started)) -lt 20 ] || fail "take_lots: $((SECONDS - started)) s"

# A line too long to keep whole is cut between characters.
out=$(GOOEY_REPLAY="$waits/long.replay" timeout 30 "$work/streams" --long-line 2>&1)
[ "$(grep -c 'with 0 that' <<<"$out")" = 3 ] && ! grep -v 'with 0 that' <<<"$out" && pass "long_line: cut between characters" || fail "long_line: $out"

# What a command leaves in its group goes when the command does, unless it's a daemon: something has to keep holding what `wl-copy` copied.
one leftover "left
leftover: exit 0" env GOOEY_REPLAY="$waits/long.replay" "$work/streams" --leftover
if gone_by_now "$work/leftover.pid"; then pass "leftover: it went with the command"; else fail "leftover: it's still running"; kill -9 "$(cat "$work/leftover.pid")"; fi
one leftover_daemon "daemon: exit 0: left" env GOOEY_REPLAY="$waits/long.replay" "$work/streams" --leftover-daemon
if kill -0 "$(cat "$work/daemon.pid")" 2>/dev/null; then pass "leftover_daemon: it stayed"; kill -9 "$(cat "$work/daemon.pid")"; else fail "leftover_daemon: it was stopped"; fi

# Closing gives what's left its 200 ms, even when the command itself exits straight away.
one grace "ready" env GOOEY_REPLAY="$waits/long.replay" "$work/streams" --grace
[ -e "$work/grace.txt" ] && pass "grace: what it left running got to clean up" || fail "grace: it was killed at once"

# Closing doesn't hang on a child that has left its group, and that child goes too.
one left_group "ready" env STREAMS_PROGRAM="$work/streams" GOOEY_REPLAY="$waits/long.replay" "$work/streams" --left-group
if gone_by_now "$work/left-group.pid"; then pass "left_group: gone"; else fail "left_group: still running"; kill -9 "$(cat "$work/left-group.pid")"; fi

# Exit codes must be real, though the program was started with SIGCHLD ignored. Ignoring it after the first command means the code is unknown, not 0.
one sigchld_inherited "no such node
wpctl: exit 3" env GOOEY_REPLAY="$waits/long.replay" bash -c 'trap "" CHLD; exec "$1" --exit-code' _ "$work/streams"
one sigchld_later "no such node
wpctl: exit -1" env ASAN_OPTIONS=detect_leaks=0 GOOEY_REPLAY="$waits/long.replay" "$work/streams" --sigchld-ignored-later

# A zero byte in an argument stops the whole command; the part before it doesn't run.
out=$(GOOEY_REPLAY="$waits/long.replay" timeout 30 "$work/streams" --refusals 2>&1); code=$?
{ [ "$code" = 0 ] && grep -qx "detached: false" <<<"$out" && [ "$(grep -c "^stream: exit -1" <<<"$out")" = 3 ] && grep -q "^command: exit -1: gooey: can't start this" <<<"$out" && [ ! -e "$work/ran-anyway" ]; } && pass "refusals: nothing ran" || fail "refusals: exit $code: $out"

# Listing a directory off the frame thread: a link counts as what it points to, a broken one is a file, and a name that can't be one line is left out.
mkdir -p "$work/listed/sub"
: > "$work/listed/a.txt"
: > "$work/listed/two
lines"
ln -s sub "$work/listed/link"
ln -s nowhere "$work/listed/broken"
printf 'wait 2\n' > "$waits/listing.replay"
one listings "a.txt | broken | link/ | sub/: exit 0
: exit 1
gooey: can't start this: it has a zero byte in an argument or path, which C would stop at: exit -1" env GOOEY_REPLAY="$waits/listing.replay" "$work/streams" --listings
mkdir -p "$work/many"
for i in $(seq 1 500); do : > "$work/many/$i"; done
one listing_in_a_frame "500 lines: exit 0" env GOOEY_REPLAY="$waits/listing.replay" "$work/streams" --listing-in-a-frame
# Listings aren't counted for an `await`, which goes by what a command or a socket reports: the 2 events are the line and the end of the listing that
# couldn't start.
printf 'wait 1\nawait 3\nwait 1\n' > "$waits/listing_await.replay"
out=$(GOOEY_AWAIT_SECONDS=1 GOOEY_REPLAY="$waits/listing_await.replay" timeout 30 "$work/streams" --listings 2>&1); code=$?
{ [ "$code" = 4 ] && grep -q "only 2 stream events" <<<"$out"; } && pass "listings aren't counted for an await" || fail "listings and await: exit $code: $out"

# What starting something detached reports, for each thing that can go wrong.
one detached "started: true
missing: false
first fork fails: false
second fork fails: false" "$work/streams" --detached
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -e "$work/detached" ] && break; sleep 0.1; done
{ [ -e "$work/detached" ] && [ ! -e "$work/detached-first" ] && [ ! -e "$work/detached-second" ]; } && pass "detached: only what said so ran" || fail "detached: $(ls "$work")"

out=$("$sloppy" test --sanitize "$here/tests/virtual_list.slop" 2>&1) && pass "virtual list: $(tail -1 <<<"$out")" || fail "virtual list: $out"
out=$(GOOEY_AWAIT_SECONDS=1 GALLERY_IMAGES="$here/tests/images" "$sloppy" test --sanitize "$here/tests/ui_test.slop" 2>&1) && pass "UiTest: $(tail -1 <<<"$out")" || fail "UiTest: $out"
printf 'wait 8\n' > "$waits/frames.replay"
printf 'wait 2\nclick 10 20\nwait 2\n' > "$waits/click.replay"
printf 'wait 182\nclick 10 20\nwait 2\n' > "$waits/ids.replay"
for replay in frames click ids; do declare "$replay=env GOOEY_REPLAY=$waits/$replay.replay $work/limits"; done
one hash "32 letters measure more than 16" $frames --hash
one whole_width "measured as drawn: true" $frames --whole-width
one words "new text after a long one: measured" $frames --words
out=$(timeout 20 $frames --lines 2>&1); code=$?
[ "$code" = 0 ] && [ "$(grep -c "gooey: clay:" <<<"$out")" = 1 ] && grep -qx "new text after a long one: measured" <<<"$out" && pass "lines: more words than fit are told once, and text after them is fine" || fail "lines: exit $code: $(tail -3 <<<"$out")"
one more_boxes "clicked" $click --too-many
one too_many "gooey: a surface has more than 32768 boxes and pieces of text, so it's blank" $frames --far-too-many
printf 'wait 3\nclick 0 350\nwait 2\n' > "$waits/item.replay"
one more_items "clicked 350" env GOOEY_REPLAY="$waits/item.replay" "$work/limits" --too-many-items
printf 'wait 1\nwait 300ms\nwait 1\n' > "$waits/clock.replay"
one clock "the clock moved 2 frames, more were drawn: true, and 300 ms went by: true" env GOOEY_REPLAY="$waits/clock.replay" "$work/limits" --clock
# `advance` jumps the clock for the next frame, taking no real time.
printf 'wait 1\nadvance 14s\nwait 1\n' > "$waits/advance.replay"
one advance "the clock moved 842 frames, more were drawn: false, and 300 ms went by: false" env GOOEY_REPLAY="$waits/advance.replay" "$work/limits" --clock
one clips "clipped boxes with their offset: 12" $frames --clips
one nested_clips "nested clip: x 50, width 50" $frames --nested-clips
printf 'wait 1\ndown 10 20\nwait 1\nup 10 20\nwait 1\nrightdown 10 20\nwait 1\nrightup 10 20\nwait 1\nmiddledown 10 20\nwait 1\nmiddleup 10 20\nwait 1\nbackclick 10 20\nwait 1\nforwardclick 10 20\nwait 1\n' > "$waits/mouse.replay"
one mouse 'left pressed, down: true
left released, down: false
right pressed
right released
middle pressed
middle released
back pressed, down: true, forward down: false
back released
forward pressed
forward released' env GOOEY_REPLAY="$waits/mouse.replay" "$work/limits" --mouse
# What comes after a clip that ended, and after one that's off the surface, is still cut by the clip around them: the bar is 300 wide in a clip of 100.
printf 'wait 3\nsnapshot drawn_clips\n' > "$waits/drawn_clips.replay"
one drawn_clips "" env GOOEY_REPLAY="$waits/drawn_clips.replay" GOOEY_SNAPSHOT_DIR="$waits" "$work/limits" --drawn-clips
[ "$("$work/ink" "$waits/drawn_clips.png" 0 25 400 60)" = "30 59 0 99" ] && pass "drawn_clips: cut by the clip around it" || fail "drawn_clips: ink at $("$work/ink" "$waits/drawn_clips.png" 0 25 400 60)"
one configs "" $frames --configs
one ids "clicked" $ids --ids
one long_name "clicked" $click --long-name
one fits_nothing "in just the room for the ellipsis: true" $frames --fits-nothing
one narrow_text "after text of no width: 300 of 300" $frames --narrow-text
one many_in_a_row "beside 200 boxes: 1280 of 1280" $frames --many-in-a-row
one long_row "24 boxes in 393217: 16384 each" $frames --long-row
one measure_first "before anything's open: true" $frames --measure-first

# Nothing else changes, so only the icon itself can make it draw again.
printf 'snapshot icon_before\nwait 8\nsnapshot icon_after\n' > "$waits/icon.replay"
one icon_changes "" env GOOEY_REPLAY="$waits/icon.replay" GOOEY_SNAPSHOT_DIR="$waits" "$work/limits" --icon-changes
cmp -s "$waits/icon_before.png" "$waits/icon_after.png" && fail "a different icon on its own didn't change the picture" || pass "a different icon on its own changes the picture"

# Clipboard text that isn't valid UTF-8 can't get into a string, where a slice in the middle of a character panics.
printf 'clipboard \251bad\nkey Ctrl+V\nwait 8\n' > "$waits/clipboard.replay"
one clipboard "the field has: ?bad" env GOOEY_REPLAY="$waits/clipboard.replay" "$work/limits" --field

# Composition text cut to size is cut between characters: 130 bytes of 2-byte characters, with room for 127.
{ printf 'compose '; for _ in $(seq 1 65); do printf '\303\251'; done; printf '\nwait 3\n'; } > "$waits/composing.replay"
one composing "composing 126 bytes" env GOOEY_REPLAY="$waits/composing.replay" "$work/limits" --composing

# 60 characters no font has: fontconfig is asked once for each, however many frames pass, and never again.
mkdir -p "$work/fc"
printf '#!/bin/sh\necho "$2" >> "%s"\n' "$work/fc/log" > "$work/fc/fc-match"
chmod +x "$work/fc/fc-match"
unrenderable=
for i in $(seq 128 187); do unrenderable=$unrenderable$(printf "\\356\\200\\$(printf %o "$i")"); done
one unrenderable "" env PATH="$work/fc:$PATH" UNRENDERABLE="$unrenderable" GOOEY_REPLAY="$waits/frames.replay" "$work/limits" --unrenderable
asked=$(wc -l < "$work/fc/log")
[ "$asked" = 60 ] && pass "unrenderable: asked 60 times for 60 characters" || fail "unrenderable: asked $asked times"

# Components in a package of their own.
"$sloppy" build --sanitize -o "$work/packaged" "$here/tests/packaged" || exit 1
printf 'wait 8\n' > "$work/packaged.replay"
one packaged_components "drew 3 frames, 180 wide" env GOOEY_REPLAY="$work/packaged.replay" "$work/packaged"

# A program can have tasks as well, with the frame loop on the one thread or on a task's stack, and a panic in a view unwinds.
printf 'wait 8\n' > "$work/tasks.replay"
out=$(GOOEY_REPLAY="$work/tasks.replay" timeout 60 "$work/tasks" 2>&1)
code=$?
[ "$code" = 0 ] && grep -qx "frames were drawn: true, values: 3" <<<"$out" && grep -qx "producer done" <<<"$out" && pass "tasks: they run when a frame parks" || fail "tasks: exit $code: $out"
out=$(GOOEY_REPLAY="$work/tasks.replay" timeout 60 "$work/tasks" --on-a-task 2>&1)
code=$?
[ "$code" = 0 ] && grep -qx "frames on a task: 3" <<<"$out" && pass "tasks: frames on a task's stack" || fail "tasks on a stack: exit $code: $out"
out=$(GOOEY_REPLAY="$work/tasks.replay" timeout 60 "$work/tasks" --panic 2>&1)
code=$?
[ "$code" = 101 ] && grep -qx "task cancelled by the panic" <<<"$out" && ! grep -q "never" <<<"$out" && pass "tasks: a panic in a view unwinds" || fail "tasks panic: exit $code: $out"
# The frame loop people get, waiting for input and tasks at once: a timer, and a socket answered from outside 430 ms after the request.
answer_late() { # one HTTP request, on the port it writes to $work/port
    rm -f "$work/port"
    python3 -c 'import socket, sys, time
s = socket.socket()
s.bind(("127.0.0.1", 0))
s.listen()
open(sys.argv[1], "w").write(str(s.getsockname()[1]))
c, _ = s.accept()
c.recv(4096)
time.sleep(0.43)
c.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")' "$work/port" &
    answerer=$!
    for _ in $(seq 1 50); do [ -s "$work/port" ] && break; sleep 0.1; done
}
answer_late
out=$(env -u GOOEY_HEADLESS SDL_VIDEODRIVER=dummy timeout 60 "$work/tasks" --wakes "$(cat "$work/port")" 2>&1)
code=$?
kill "$answerer" 2>/dev/null
wait "$answerer" 2>/dev/null
[ "$code" = 0 ] && [ "$out" = "timer, under 50 ms late: true
socket: ok, under 20 ms late: true
frames: true" ] && pass "tasks: a timer and a socket wake the frame loop as they happen" || fail "tasks wakes: exit $code: $out"
# A task walking a folder on a slow disk holds up only itself. Opening each directory and looking at each entry takes 150 ms, so the walk takes 1.35 s.
# Done on the frame's thread, it stopped frames and the socket for 150 ms at a time.
"${SLOPPY_CC:-clang}" -O1 -shared -fPIC -o "$work/slow_fs.so" "$here/tests/slow_fs.c" || exit 1
mkdir -p "$work/slow/sub"
: > "$work/slow/a.sql"
: > "$work/slow/sub/b.sql"
: > "$work/slow/sub/c.sql"
answer_late
out=$(env -u GOOEY_HEADLESS SDL_VIDEODRIVER=dummy LD_PRELOAD="$work/slow_fs.so" SLOW_FS_DIR="$work/slow" SLOW_FS_MS=150 timeout 60 "$work/tasks" --slow-listing "$(cat "$work/port")" "$work/slow" 2>&1)
code=$?
kill "$answerer" 2>/dev/null
wait "$answerer" 2>/dev/null
[ "$code" = 0 ] && [ "$out" = "socket while listing: ok, under 20 ms late: true
listed 3 files in 2 folders, taking over a second: true
frames while it listed: over 50: true, none more than 50 ms apart: true" ] && pass "tasks: a slow disk holds up the task listing it, and not frames or the socket" || fail "tasks slow listing: exit $code: $out"

# SDL's dummy driver has no refresh rate, which Gooey takes as 60 Hz, and no compositor to say when it's ready, so this is the clock's pacing.
out=$(env -u GOOEY_HEADLESS SDL_VIDEODRIVER=dummy GOOEY_MOTION=1000,1 timeout 30 "$work/limits" --pointer 2>&1)
paced "motion at 1000 Hz, by the clock" 60 "$out"

expect_failure() {
    local what=$1 want_exit=$2 want_text=$3
    shift 3
    local out code
    out=$(timeout 60 "$@" 2>&1)
    code=$?
    if [ "$code" = "$want_exit" ] && grep -qF -- "$want_text" <<<"$out"; then
        pass "negative control: $what"
    else
        fail "negative control: $what: exit $code, wanted $want_exit and \"$want_text\": $out"
    fi
}

mkdir -p "$work/neg"
# A picture of something else doesn't match the golden under the comparison above.
printf 'await 3\n@bar snapshot bar\n' > "$work/neg/golden.replay"
GOOEY_REPLAY="$work/neg/golden.replay" GOOEY_SNAPSHOT_DIR="$work/neg" "$work/gallery" > /dev/null 2>&1
if cmp -s "$here/snapshots/calendar.png" "$work/neg/bar.png"; then fail "negative control: another picture matched"; elif [ -e "$work/neg/bar.png" ]; then pass "negative control: a picture that isn't the golden"; else fail "negative control: no picture was taken"; fi

printf '@bar expect bar,calendar\n' > "$work/neg/expect.replay"
expect_failure "surfaces that aren't there" 4 "expected surfaces" env GOOEY_REPLAY="$work/neg/expect.replay" "$work/gallery"

printf 'await 3\n@bar click 720 16\nwait 1\n@bar expect bar\n' > "$work/neg/expect2.replay"
expect_failure "a surface that is there" 4 "has \`bar,calendar\`" env GOOEY_REPLAY="$work/neg/expect2.replay" "$work/gallery"

printf '@calendar click 5 5\n' > "$work/neg/target.replay"
expect_failure "input for a surface that isn't declared" 4 "no surface called" env GOOEY_REPLAY="$work/neg/target.replay" "$work/gallery"

printf 'await 99\n' > "$work/neg/await.replay"
expect_failure "stream events that never come" 4 "stream events so far" env GOOEY_AWAIT_SECONDS=1 GOOEY_REPLAY="$work/neg/await.replay" "$work/gallery"

printf 'snapshot nothing\n' > "$work/neg/snapshot.replay"
expect_failure "a picture of nothing" 4 "nothing to snapshot" env GOOEY_REPLAY="$work/neg/snapshot.replay" "$work/streams" --flood

printf 'bounce 1 2\n' > "$work/neg/bad.replay"
expect_failure "a replay line it can't read" 1 "can't read" env GOOEY_REPLAY="$work/neg/bad.replay" "$work/gallery"
printf 'wait 2h\n' > "$work/neg/unit.replay"
expect_failure "a wait in a unit it doesn't know" 1 "can't read: wait 2h" env GOOEY_REPLAY="$work/neg/unit.replay" "$work/gallery"
printf 'type %0128d\n' 0 > "$work/neg/long_type.replay"
expect_failure "a type line too long to hold" 1 "holds at most 127 bytes, and this one has 128" env GOOEY_REPLAY="$work/neg/long_type.replay" "$work/gallery"

# The checks inside the streams test catch what they check for.
negative=$(GOOEY_REPLAY="$here/replays/streams.replay" timeout 60 "$work/streams" --negative 2>&1)
grep -qx "file descriptors: 1 more" <<<"$negative" && pass "negative control: a leaked file descriptor is seen" || fail "negative control: leaked fd: $negative"
grep -qx "children: 1" <<<"$negative" && pass "negative control: a zombie is seen" || fail "negative control: zombie: $negative"

if [ -n "${wayland:-}" ]; then
    wait "$wayland"
    cat "$work/wayland.out"
    failures=$((failures + $(cat "$work/wayland.failures" 2>/dev/null || echo 1)))
fi

finish_tests
