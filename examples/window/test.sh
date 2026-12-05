#!/usr/bin/env bash
# A plain window through recorded input, on a canvas at 1x and 2x and through SDL's real window calls on its `dummy` driver. Nothing here opens a window on a
# display, on any system. Pictures are compared byte for byte with Linux's, which another FreeType won't match, so elsewhere a difference is only reported.
# `--bless` rewrites the goldens: look at them before keeping them.
set -u
guard_seconds=600
. "$(dirname "$0")/../../compiler/tests/guard.sh"
here=$(cd "$(dirname "$0")" && pwd)
compiler=$(cd "$here/../../compiler" && pwd)
sloppy=${SLOPPY:-$compiler/build/sloppy}
work=$compiler/build/window-test-$$
mkdir -p "$work/1x" "$work/2x" "$work/dummy"
trap 'rm -rf "${work:?}"' EXIT
bless=${1:-}
ulimit -c 0


unset WAYLAND_DISPLAY DISPLAY
export SLOPPY_CHECK_LEAKS=1

"$sloppy" build --sanitize -o "$work/window" "$here/window.slop" || exit 1
"$sloppy" build --sanitize -o "$work/streams" "$here/tests/streams.slop" || exit 1
"$sloppy" build --sanitize -o "$work/layer" "$here/tests/layer.slop" || exit 1
"$sloppy" build --sanitize -o "$work/no_size" "$here/tests/no_size.slop" || exit 1
"$sloppy" build --sanitize -o "$work/input" "$here/tests/input.slop" || exit 1
"$sloppy" build --sanitize -o "$work/borders" "$here/tests/borders.slop" || exit 1
"$sloppy" build --sanitize -o "$work/paint" "$here/tests/paint.slop" || exit 1
"$sloppy" build --sanitize -o "$work/ease" "$here/tests/ease.slop" || exit 1
"$sloppy" build --sanitize -o "$work/ease_idle" "$here/tests/ease_idle.slop" || exit 1
"$sloppy" build --sanitize -o "$work/bands" "$here/tests/bands.slop" || exit 1
"$sloppy" build --sanitize -o "$work/frame_ms" "$here/tests/frame_ms.slop" || exit 1

# A replay named `$1` whose output must be exactly `$3`, with its pictures in `$work/$2` and the rest of the arguments as its environment.
replay() {
    local what=$1 dir=$2 want=$3
    shift 3
    local out code
    out=$(timeout 60 env GOOEY_REPLAY="$here/replays/window.replay" GOOEY_SNAPSHOT_DIR="$work/$dir" "$@" "$work/window" 2>&1)
    code=$?
    if [ "$code" = 0 ] && [ "$out" = "$want" ]; then pass "$what: its output is as expected"; else fail "$what: exit $code: $out"; fi
}
clicks='clicks: 1
clicks: 2'
replay "at 1x" 1x "$clicks" GOOEY_HEADLESS=1
replay "at 2x" 2x "$clicks" GOOEY_HEADLESS=1 GOOEY_HEADLESS_SCALE=2
replay "through SDL's own windows" dummy "$clicks" SDL_VIDEODRIVER=dummy

# Rounded borders, in the same pictures as the rest.
printf 'wait 2\nsnapshot borders\n' > "$work/borders.replay"
printf 'wait 2\nsnapshot paint_first\nkey A\nwait 1\nsnapshot paint_other_words\n' > "$work/paint.replay"
for scale in 1 2; do
    out=$(timeout 60 env GOOEY_HEADLESS=1 GOOEY_HEADLESS_SCALE=$scale GOOEY_REPLAY="$work/borders.replay" GOOEY_SNAPSHOT_DIR="$work/${scale}x" "$work/borders" 2>&1) && [ -z "$out" ] || fail "borders at ${scale}x: $out"
    out=$(timeout 60 env GOOEY_HEADLESS=1 GOOEY_HEADLESS_SCALE=$scale GOOEY_REPLAY="$work/paint.replay" GOOEY_SNAPSHOT_DIR="$work/${scale}x" "$work/paint" 2>&1) && [ -z "$out" ] || fail "paint at ${scale}x: $out"
done

if [ "$bless" = "--bless" ]; then
    rm -f "$here"/snapshots/*.png "$here"/snapshots_2x/*.png
    mkdir -p "$here/snapshots" "$here/snapshots_2x"
    cp "$work"/1x/*.png "$here/snapshots/"
    cp "$work"/2x/*.png "$here/snapshots_2x/"
    echo "blessed $(ls "$here/snapshots" "$here/snapshots_2x" | grep -c png) pictures"
    finish_tests
fi

# Every picture against its golden, and none without one.
compare() {
    local golden=$1 got=$2 pictures=0 different=
    for picture in "$golden"/*.png; do
        pictures=$((pictures + 1))
        cmp -s "$picture" "$got/$(basename "$picture")" || different="$different $(basename "$picture")"
    done
    [ "$pictures" -gt 0 ] || fail "no golden pictures in $golden"
    local extra
    extra=$(comm -13 <(ls "$golden") <(ls "$got"))
    [ -z "$extra" ] || fail "pictures with no golden: $extra"
    if [ -z "$different" ]; then
        pass "$pictures pictures in $(basename "$golden") match their goldens"
    elif [ "$(uname -s)" = Linux ]; then
        fail "different from $(basename "$golden"):$different"
    else
        skip "$(basename "$golden"): these aren't byte for byte what Linux drew, which another FreeType wouldn't be:$different"
    fi
}
compare "$here/snapshots" "$work/1x"
compare "$here/snapshots_2x" "$work/2x"

# A PNG says how big it is at bytes 16 to 24.
size_of() { od -A n -t u1 -j 16 -N 8 "$1" | awk '{ print $1 * 16777216 + $2 * 65536 + $3 * 256 + $4, $5 * 16777216 + $6 * 65536 + $7 * 256 + $8 }'; }
sized() {
    local picture=$1 want=$2 got
    got=$(size_of "$picture")
    [ "$got" = "$want" ] && pass "$(basename "$(dirname "$picture")")/$(basename "$picture") is $want pixels" || fail "$picture is $got pixels, wanted $want"
}
sized "$work/1x/first.png" "560 360"
sized "$work/1x/bigger.png" "720 480"
sized "$work/1x/moved_to_hidpi.png" "1120 720"
sized "$work/1x/back.png" "560 360"
sized "$work/2x/first.png" "1120 720"
sized "$work/2x/smaller.png" "600 400"

# SDL's own window calls draw what the canvas does, with no display to differ. Its dummy driver can't change scale, so that one's left out.
for name in first used caret_moved bigger smaller back; do
    cmp -s "$work/1x/$name.png" "$work/dummy/$name.png" || fail "a real window drew $name differently"
done
[ "$failures" = 0 ] && pass "a real window draws what the canvas does"

# Asked to close, and only going when it says so. A command's lines and exit code, and a stream's end, on any system.
out=$(GOOEY_HEADLESS=1 GOOEY_SNAPSHOT_DIR="$work" GOOEY_REPLAY="$here/replays/streams.replay" timeout 60 "$work/streams" 2>&1)
code=$?
want='line: one
line: two without an end
exit 3
asked to close 1
asked to close 2'
if [ "$code" = 0 ] && [ "$out" = "$want" ]; then pass "streams and closing"; else fail "streams and closing: exit $code: $out"; fi
sized "$work/still_the_same_size.png" "200 100" # the width it asks for changed, but that's only where it starts

# Every key that means something, Shift and sideways on the wheel, and commands with something on stdin, however much and whether they read it.
out=$(GOOEY_HEADLESS=1 GOOEY_AWAIT_SECONDS=30 GOOEY_REPLAY="$here/replays/input.replay" timeout 60 "$work/input" 2>&1)
code=$?
want='fed: 0: 7: [one|two]
big: 0: 2999999: [xxxxxxx]
unread: 0: 0: []
refused: -1: 89: [gooey: ]
Digit0 ctrl=false shift=false alt=false super=false
Digit9 ctrl=false shift=false alt=false super=false
Minus ctrl=false shift=false alt=false super=false
Equals ctrl=false shift=false alt=false super=false
LeftBracket ctrl=false shift=false alt=false super=false
RightBracket ctrl=false shift=false alt=false super=false
Backslash ctrl=false shift=false alt=false super=false
Semicolon ctrl=false shift=false alt=false super=false
Apostrophe ctrl=false shift=false alt=false super=false
Comma ctrl=false shift=false alt=false super=false
Period ctrl=false shift=false alt=false super=false
Slash ctrl=false shift=false alt=false super=false
Backquote ctrl=false shift=false alt=false super=false
F1 ctrl=false shift=false alt=false super=false
F12 ctrl=false shift=false alt=false super=false
Z ctrl=true shift=true alt=false super=false
F4 ctrl=false shift=false alt=true super=false
Period ctrl=false shift=false alt=false super=true
Digit7 ctrl=true shift=true alt=true super=true
typed: é!
sideways: 2.0
shift held: true
shift held: false'
if [ "$code" = 0 ] && [ "$out" = "$want" ]; then pass "keys, and what commands get on stdin"; else fail "keys and stdin: exit $code: $out"; fi

# The system asking it to quit is the close button for a window, which can say it isn't ready: `streams` only goes the second time. Real signals, so no replay.
# With --foreground; otherwise a signal would reach it twice, directly and through its group, which would count as its second time being asked.
timeout --foreground -s KILL 30 env SDL_VIDEODRIVER=dummy "$work/streams" > "$work/signalled" 2>&1 &
signalled=$!
sleep 1
kill -TERM "$signalled"
sleep 1
grep -q 'asked to close 1' "$work/signalled" || fail "SIGTERM didn't ask: $(cat "$work/signalled")"
kill -0 "$signalled" 2>/dev/null || fail "the first SIGTERM ended it, before it said it could go"
kill -TERM "$signalled"
wait "$signalled"
code=$?
grep -q 'asked to close 2' "$work/signalled" && [ "$code" = 0 ] && pass "being told to quit asks a window first" || fail "SIGTERM: exit $code: $(cat "$work/signalled")"

# Drawing only what changed, against drawing all of it, in the places where the two could differ.
for scale in 1 2; do
    mkdir -p "$work/bands_$scale"
    out=$(GOOEY_HEADLESS=1 GOOEY_HEADLESS_SCALE=$scale GOOEY_REPLAY="$here/replays/bands.replay" GOOEY_SNAPSHOT_DIR="$work/bands_$scale" timeout 60 "$work/bands" 2>&1) || fail "bands at ${scale}x: $out"
    cmp -s "$work/bands_$scale/part_other.png" "$work/bands_$scale/whole_other.png" && cmp -s "$work/bands_$scale/part_first.png" "$work/bands_$scale/whole_first.png" && ! cmp -s "$work/bands_$scale/whole_first.png" "$work/bands_$scale/whole_other.png" \
        && pass "drawing what changed is the same as drawing it all, at ${scale}x" || fail "drawing what changed isn't the same as drawing it all, at ${scale}x"
done

# What eases, frame by frame, and that it's all there at once until a replay says otherwise.
out=$(GOOEY_HEADLESS=1 GOOEY_REPLAY="$here/replays/ease.replay" timeout 60 "$work/ease" 2>&1)
code=$?
if [ "$code" = 0 ] && [ "$out" = "$(cat "$here/tests/ease.expected")" ]; then pass "what eases, step by step"; else fail "easing: exit $code: $(diff <(printf '%s\n' "$out") "$here/tests/ease.expected")"; fi

# With no replay and no input, on the loop a person gets: it asks for the frames it takes and then none. The first picture is half way, and it's there in about 8 frames at 60 Hz.
out=$(env SDL_VIDEODRIVER=dummy timeout 30 "$work/ease_idle" 2>&1)
code=$?
moving=$(sed -n 's/^moving //p' <<<"$out")
after=$(sed -n 's/^after //p' <<<"$out")
first=$(sed -n 's/^first step //p' <<<"$out")
if [ "$code" = 0 ] && [ "${moving:-0}" -ge 5 ] && [ "${moving:-99}" -le 12 ] && [ "${after:-99}" -le 2 ] && [ "${first:-0}" -ge 40 ]; then pass "what eases wakes the loop until it's there, then doesn't: moving $moving, after $after, first step $first%"; else fail "what eases and the loop: exit $code: $out"; fi
out=$(env SDL_VIDEODRIVER=dummy GOOEY_NO_MOTION=1 timeout 30 "$work/ease_idle" 2>&1)
if grep -qx 'moving 0' <<<"$out"; then pass "GOOEY_NO_MOTION: nothing eases"; else fail "GOOEY_NO_MOTION: $out"; fi

# What frames take, for a status bar: some time on the real loop, and none in a replay, whose pictures would change with it.
out=$(env SDL_VIDEODRIVER=dummy timeout 30 "$work/frame_ms" 2>&1)
[ "$out" = "frame ms: true" ] && pass "frameDuration: what frames take" || fail "frameDuration on the loop: $out"
printf 'wait 12
' > "$work/frame_ms.replay"
out=$(GOOEY_HEADLESS=1 GOOEY_REPLAY="$work/frame_ms.replay" timeout 30 "$work/frame_ms" 2>&1)
[ "$out" = "frame ms: false" ] && pass "frameDuration: nothing in a replay" || fail "frameDuration in a replay: $out"

# The frame log: what a picture took and how many frames after the press it came, on a line each, and a summary. With a press that's answered by the second frame, not the first.
mkdir -p "$work/logged"
out=$(GOOEY_HEADLESS=1 GOOEY_REPLAY="$here/replays/window.replay" GOOEY_SNAPSHOT_DIR="$work/logged" GOOEY_FRAME_LOG="$work/frames.tsv" timeout 60 "$work/window" 2>&1)
code=$?
[ "$code" = 0 ] && [ "$out" = "$clicks" ] || fail "with a frame log: exit $code: $out"
if awk -F'\t' '/^#/ { next } NF != 12 { bad = 1 } $3 == "press" && $4 != "-" { pressed++ } END { exit bad || !pressed }' "$work/frames.tsv" \
    && grep -q '^# frame' "$work/frames.tsv" && grep -q '^# [0-9]*x[0-9]* points' "$work/frames.tsv" \
    && grep -q '^# press, release or key to picture: [0-9]* of them, half within' "$work/frames.tsv" && grep -q '^# making a picture' "$work/frames.tsv"; then
    pass "the frame log says what happened"
else
    fail "the frame log: $(cat "$work/frames.tsv")"
fi
for name in first used caret_moved; do
    cmp -s "$work/1x/$name.png" "$work/logged/$name.png" || fail "logging frames changed the picture $name"
done
out=$(env GOOEY_HEADLESS=1 GOOEY_REPLAY="$here/replays/window.replay" GOOEY_FRAME_LOG=/nonexistent/dir/log timeout 60 "$work/window" 2>&1)
code=$?
[ "$code" != 0 ] && grep -qF "can't write" <<<"$out" && pass "a frame log it can't write says so" || fail "a frame log it can't write: exit $code: $out"

# Each of these is a clear refusal.
expect_failure() {
    local what=$1 text=$2 out code
    shift 2
    out=$(timeout 60 env "$@" 2>&1)
    code=$?
    if [ "$code" != 0 ] && grep -qF "$text" <<<"$out"; then pass "$what"; else fail "$what: exit $code: $out"; fi
}
expect_failure "a layer-shell surface with no Wayland says to use a window" 'A `Window` works anywhere' SDL_VIDEODRIVER=dummy GOOEY_REPLAY="$here/replays/streams.replay" "$work/layer"
expect_failure "a window with no size" "needs a width and a height" GOOEY_HEADLESS=1 GOOEY_REPLAY="$here/replays/streams.replay" "$work/no_size"
printf 'scale\n' > "$work/bad.replay"
expect_failure "a replay line it can't read" "can't read" GOOEY_HEADLESS=1 GOOEY_REPLAY="$work/bad.replay" "$work/window"

finish_tests
