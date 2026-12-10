#!/usr/bin/env bash
# `import std/term`: styles in tests/term/term.slop, and then raw mode, keys, prompts, colors and sizes on a pseudo-terminal that tests/term/pty.c opens for each run, so
# nothing reaches the terminal this was started from. The programs are built under ASan and UBSan with leak checks, and with --release. keys.slop has no tasks, and a
# copy of it has, as stdin is read and waited for differently with them.
set -u
guard_seconds=600
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
work=$PWD/build/term
rm -rf "$work"
mkdir -p "$work"
export SLOPPY_CHECK_LEAKS=1
unset NO_COLOR FORCE_COLOR
export TERM=xterm-256color

test_area="term"
has() { grep -q -- "$2" "$1"; }
has_not() { ! grep -q -- "$2" "$1"; }
no_reports() { has_not "$1" 'AddressSanitizer\|LeakSanitizer\|runtime error\|leaked '; }

${CC:-cc} -O1 -o "$work/pty" tests/term/pty.c || exit 1

for colors in FORCE_COLOR NO_COLOR; do
    env "$colors=1" build/sloppy test --sanitize tests/term/term.slop >"$work/out" 2>&1
    code=$?
    if [ "$code" -eq 0 ] && has "$work/out" ', 0 failed' && no_reports "$work/out"; then
        pass "styles with $colors: $(tail -1 "$work/out")"
    else
        fail "styles with $colors: exit code $code"
        sed 's/^/  | /' "$work/out" | tail -30
    fi
done

# A run on a terminal of its own: a name, then the steps `pty` takes, then the program and its arguments. What it wrote is in $work/NAME.out, and what `pty` said in
# $work/NAME.said. True if each step went as it says, and the terminal was as it started at the end.
on_pty() {
    local name=$1 steps=$2
    shift 2
    printf '%s\n' "$steps" >"$work/$name.script"
    timeout -k 5 60 "$work/pty" "$work/$name.script" "$work/$name.out" 100 30 -- "$@" >"$work/$name.said" 2>&1
}
said() { has "$work/$1.said" "^$2\$"; }
wrote() { grep -qF -- "$2" "$work/$1.out"; }

sed 's|^  // TASKS ||' tests/term/keys.slop >"$work/keys_tasks.slop"
for flavour in sanitized release; do
    how=--release
    [ "$flavour" = sanitized ] && how=--sanitize
    for program in keys keys_tasks; do
        source=tests/term/$program.slop
        [ "$program" = keys_tasks ] && source=$work/keys_tasks.slop
        build/sloppy build "$how" -o "$work/$program" "$source" || exit 1
        run=$work/$program
        what="$flavour, $program"

        name=${flavour}_${program}_keys
        steps=$'wait ready\nexpect raw\nsend a\nsend \\xc3\npause 20\nsend \\xa9\nsend \\e\npause 20\nsend [A\nsend \\e\npause 300\nsend \\x03\nsend \\eOP'
        steps+=$'\nsend \\e[3~\nsend \\e[1;5C\nsend \\r\nsend \\x7f\nsend \\ex\nsend \\e[Z\nsend \\e[99~\nsend \\e[24~\nsend \\e[5~\nsend \\t\nsend \\xff\nsend q\nwait done'
        check "$what: keys, and the terminal is put back" on_pty "$name" "$steps" "$run" keys
        tr -d '\r' <"$work/$name.out" | sed -n 's/^key //p' | tr '\n' ' ' >"$work/$name.keys"
        is "$what: each key" "Char('a') Char('é') Up Escape Ctrl('c') F(1) Delete Right Enter Backspace Alt('x') BackTab F(12) PageUp Tab Char('�') Char('q') " "$(cat "$work/$name.keys")"
        check "$what: keys, no reports" no_reports "$work/$name.out"

        name=${flavour}_${program}_panic
        check "$what: a panic puts it back" on_pty "$name" $'wait ready\nexpect raw\nsend x' "$run" panic
        check "$what: and it's a panic" said "$name" "exit 101"
        name=${flavour}_${program}_exit
        check "$what: exit puts it back" on_pty "$name" $'wait ready\nexpect raw\nsend x' "$run" exit
        check "$what: and exits with 3" said "$name" "exit 3"
        for signal in TERM:15 INT:2 HUP:1; do
            name=${flavour}_${program}_${signal%:*}
            check "$what: SIG${signal%:*} puts it back" on_pty "$name" $'wait ready\nexpect raw\nsignal '"${signal%:*}" "$run" wait
            check "$what: and still ends the program" said "$name" "signal ${signal#*:}"
        done
        name=${flavour}_${program}_tstp
        # In a group with no shell to continue it, SIGTSTP doesn't stop a program, so this only sees the terminal go back to raw after it.
        check "$what: raw again after SIGTSTP" on_pty "$name" $'wait ready\nexpect raw\nsignal TSTP\npause 100\nexpect raw\nsend x\nwait still here\nwait still here' "$run" wait
        name=${flavour}_${program}_nested
        check "$what: raw inside raw" on_pty "$name" $'wait inner\nwait ready\nexpect raw\nsend x\nwait done' "$run" nested

        name=${flavour}_${program}_prompts
        steps=$'wait Name? \nsend Ada\\r\nwait City? [Oslo] \nsend \\r\nwait Password? \nexpect noecho\nsend hunter2\\r\nwait Sure? [y/N] \nsend maybe\\r'
        steps+=$'\nwait Please answer y or n. \nsend YES\\r\nwait large\nexpect raw\nsend \\e[B\nsend \\r\nwait done'
        check "$what: prompts" on_pty "$name" "$steps" "$run" prompts
        tr -d '\r' <"$work/$name.out" >"$work/$name.text"
        check "$what: ask" has "$work/$name.text" '^name Ada$'
        check "$what: ask, with a default" has "$work/$name.text" '^city Oslo$'
        check "$what: password" has "$work/$name.text" '^password 7$'
        check "$what: a password isn't shown" has_not "$work/$name.text" 'hunter2'
        check "$what: confirm" has "$work/$name.text" '^sure true$'
        check "$what: choose" has "$work/$name.text" '^chose 1$'
        check "$what: choose leaves what was chosen" has "$work/$name.text" 'J  medium$'
        name=${flavour}_${program}_escape
        check "$what: Escape chooses nothing" on_pty "$name" $'wait large\nsend \\e\nwait chose -1' "$run" choose
        name=${flavour}_${program}_interrupt
        check "$what: Ctrl+C in choose" on_pty "$name" $'wait large\nexpect raw\nsend \\x03' "$run" choose
        check "$what: is SIGINT" said "$name" "signal 2"

        # Without a terminal, a plain line each.
        printf 'Ada\n\nhunter2\nyes\nlarge\n' | "$run" prompts >"$work/lines.out" 2>"$work/lines.err"
        is "$what: prompts without a terminal" "name Ada|city Oslo|password 7|sure true|chose 2|done|" "$(tr '\n' '|' <"$work/lines.out")"
        check "$what: and they ask on stderr" has "$work/lines.err" '^  3) large$'
        printf '7\n1\n' | "$run" choose >"$work/lines.out" 2>"$work/lines.err"
        check "$what: a number out of range asks again" has "$work/lines.err" 'Please answer a number from 1 to 3'
        check "$what: and then takes one" has "$work/lines.out" '^chose 0$'
        "$run" prompts </dev/null >"$work/lines.out" 2>"$work/lines.err"
        is "$what: the end of the input" "name (none)|city (none)|password -1|sure false|chose -1|done|" "$(tr '\n' '|' <"$work/lines.out")"
        no_reports "$work/lines.err" || fail "$what: prompts without a terminal had reports"
    done
done

for flavour in sanitized release; do
    how=--release
    [ "$flavour" = sanitized ] && how=--sanitize
    build/sloppy build "$how" -o "$work/stop" tests/term/stop.slop || exit 1
    for when in early late; do
        name=${flavour}_stop_$when
        check "$flavour: a program that hears SIGTERM, taken $when" on_pty "$name" $'wait ready\nexpect raw\nsignal TERM\nwait stopped' "$work/stop" "$when"
        check "$flavour: ends by itself, $when" said "$name" "exit 0"
        check "$flavour: runs to the end of raw, $when" wrote "$name" stopping
    done
    build/sloppy build "$how" -o "$work/hup" tests/term/hup.slop || exit 1
    for when in before inside; do
        name=${flavour}_hup_$when
        check "$flavour: SIGHUP to process.onSignal, given $when raw mode" on_pty "$name" $'wait ready\nexpect raw\nsignal HUP\nwait heard\nexpect raw\nsend x\nwait done' "$work/hup" "$when"
        check "$flavour: and it goes on to the end, $when" said "$name" "exit 0"
    done
    build/sloppy build "$how" -o "$work/call" tests/term/call.slop || exit 1
    name=${flavour}_call
    check "$flavour: process.call inside raw" on_pty "$name" $'wait ready\nexpect raw\nsend x\nwait it gave 0\nexpect raw\nsend x\nwait done' "$work/call"
    check "$flavour: and what it runs has the terminal as it was" wrote "$name" "cooked for it"
done

# Colors are a terminal's, unless the environment says otherwise.
keys=$work/keys
red=$'\e[31mred\e[39m'
on_pty colors "wait err" "$keys" colors
check "on a terminal, colors" wrote colors "out $red true"
check "and on stderr" wrote colors "err $red true"
on_pty no_color "wait err" env NO_COLOR=1 "$keys" colors
check "NO_COLOR" wrote no_color "out red false"
on_pty dumb "wait err" env TERM=dumb "$keys" colors
check "TERM=dumb" wrote dumb "out red false"
on_pty forced_off "wait err" env FORCE_COLOR=0 "$keys" colors
check "FORCE_COLOR=0" wrote forced_off "out red false"
"$keys" colors >"$work/piped.out" 2>"$work/piped.err" </dev/null
check "a pipe has no color" has "$work/piped.out" '^out red false$'
FORCE_COLOR=1 NO_COLOR=1 "$keys" colors >"$work/piped.out" 2>"$work/piped.err" </dev/null
check "FORCE_COLOR wins" grep -qF "out $red true" "$work/piped.out"

# Its size, and again after it changes.
on_pty size $'wait size 100 30\nresize 120 40\nsend \\r\nwait size 120 40' "$keys" size
check "the size, and after a resize" said size "exit 0"
printf '\n' | "$keys" size >"$work/piped.out" 2>&1
check "no terminal, no size" has "$work/piped.out" '^size 0 0$'

build/sloppy build --sanitize -o "$work/background" tests/term/background.slop || exit 1
${CC:-cc} -O1 -o "$work/prompt" tests/term/prompt.c || exit 1
on_pty background "wait done" "$work/background" "$work/prompt"
check "a child in a group of its own that reads the terminal gets an error and ends" wrote background "read gave 1, settings read, and it exited with 0"
# What it did write, as on Alpine, where `sh` is BusyBox's, this failed and nothing said how.
wrote background "read gave 1, settings read, and it exited with 0" || sed 's/^/  wrote: /' "$work/background.out"
check "and one that changes the terminal's settings is stopped, and they stay" wrote background "changing the terminal stopped it: true, and the settings are as they were: true"
check "and it isn't stopped once it has been killed and waited for" wrote background "and once it's killed and waited for, it's stopped: false"
check "a password prompt, which turns the echo off, is stopped until it's killed, and the echo stays on" wrote background "a password prompt is stopped: true, ended: false, said something: false, killed: 137, stopped: false, settings as they were: true"
# The same prompt in the foreground gets as far as reading, so it's the group that stopped it.
on_pty prompt $'wait echo off\nexpect noecho\nsend secret\\r\nwait read 7' "$work/prompt"
check "and the same prompt in the foreground turns it off and reads" said prompt "exit 0"

# `log` colors its levels on a terminal, and only there.

build/sloppy build --release -o "$work/logs" tests/term/logs.slop || exit 1
on_pty logs "wait broken" "$work/logs"
check "log's levels in color on a terminal" wrote logs $'\e[32mINFO\e[39m  app: hello'
check "each its own" wrote logs $'\e[31mERROR\e[39m app: broken'
on_pty logs_no_color "wait broken" env NO_COLOR=1 "$work/logs"
check "log's levels without color under NO_COLOR" wrote logs_no_color ' INFO  app: hello'
"$work/logs" >"$work/piped.out" 2>&1
check "log's levels without color in a pipe" has_not "$work/piped.out" $'\e'

build/sloppy emit-c tests/image/plain.slop >"$work/plain.c" 2>"$work/err"
check "a program that doesn't import it has none of it" [ -s "$work/plain.c" ] && check "not even a name" sh -c "! grep -q 'sl_term' '$work/plain.c'"

if [ "$failures" -gt 0 ]; then
    echo "FAILED tests/term: $failures"
    for said in "$work"/*.said; do
        [ "$(wc -l <"$said")" -gt 2 ] && { echo "== $said"; cat "$said"; }
    done
    exit 1
fi
echo "ok tests/term"
