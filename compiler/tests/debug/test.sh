#!/usr/bin/env bash
# A program in gdb, without anyone at it: a breakpoint on a line of a `.slop` file is hit, stepping goes by its lines and over what's generated, and a
# backtrace says where in the source each frame is. Without gdb there's nothing to check, which is a skip here. tests/image/suite.sh leaves this out, as its image has no gdb.
set -u
guard_seconds=300
. "$(dirname "$0")/../guard.sh"
cd "$(dirname "$0")/../.."
ulimit -c 0
command -v gdb >/dev/null || skip_all "debugging: gdb isn't installed"
work=$PWD/build/debug
rm -rf "$work"
mkdir -p "$work"
sloppy=$PWD/build/sloppy

test_area="debug"
has() { grep -q -- "$2" "$1"; }
has_not() { ! grep -q -- "$2" "$1"; }
is_one() { [ "$1" = 1 ]; }
# A session: what to call its output, the program, then gdb's commands, one an argument. Nothing of the user's is read, and nothing waits for a terminal.
session() {
    local out=$work/$1.out program=$2 commands=()
    shift 2
    for command in "$@"; do commands+=(-ex "$command"); done
    timeout -k 5 60 gdb -q -nx -batch -iex "add-auto-load-safe-path $work" -ex 'set debuginfod enabled off' -ex 'set style enabled off' -ex 'set confirm off' "${commands[@]}" "$program" >"$out" 2>&1 </dev/null
}

# The ordinary x86-64 writer has line tables even without -g.
if [ "$(uname -m)" = x86_64 ]; then
    "$sloppy" build --backend native -o "$work/native" tests/debug/shop.slop || { fail "shop.slop builds with the native writer"; finish_tests; }
    session native-lines "$work/native" 'break shop.slop:14' 'run' 'backtrace'
    check "a breakpoint in an ordinary native build" has "$work/native-lines.out" '^#0 .*total.* at .*shop.slop:14'
    check "the caller's line in a native backtrace" has "$work/native-lines.out" '^#1 .*main.* at .*shop.slop:38'
fi

"$sloppy" build -g -o "$work/shop" tests/debug/shop.slop || { fail "shop.slop builds with -g"; finish_tests; }

# A function value that takes a decimal, which C gets through a pointer and copies: the copy is what's marked as generated, and not what it's read from.
"$sloppy" build -g -o "$work/decimals" tests/run/decimal_function_values.slop >"$work/decimals.build" 2>&1
is "a lambda taking a decimal builds with -g" 0 "$?"
"$work/decimals" >"$work/decimals.out" 2>&1
is "and says what it should" "$(sed -n 's|.*// expect: ||p' tests/run/decimal_function_values.slop)" "$(cat "$work/decimals.out")"

# The same program in two directories, as in two checkouts, built with one cache: each has its own source, which is what an editor asks for a breakpoint in.
for checkout in one two; do
    mkdir -p "$work/$checkout"
    cp tests/debug/waits.slop "$work/$checkout/"
    (cd "$work/$checkout" && "$sloppy" build -g -o waits waits.slop) || fail "waits.slop builds in $checkout"
    session "$checkout" "$work/$checkout/waits" 'list main' 'info source'
    check "a program is debugged by the source it was built from, in directory $checkout" has "$work/$checkout.out" "^Located in $work/$checkout/waits.slop$"
done

session lines "$work/shop" 'break shop.slop:39' 'run' 'step' 'next' 'next' 'next' 'backtrace' 'next' 'next'
check "a breakpoint on a line is hit" has "$work/lines.out" 'Breakpoint 1, .*main.* at .*shop.slop:39'
check "step goes into a function, at its first line" has "$work/lines.out" 'parseAge.* (text=.* at .*shop.slop:20'
check "next goes by lines of the source" has "$work/lines.out" '^21[[:space:]].*if age < 0'
check "and on to the line after" has "$work/lines.out" '^22[[:space:]].*return Ok(age)'
check "and back out to the caller's next line" has "$work/lines.out" 'main.* at .*shop.slop:40'
check "a backtrace has the source's lines" has "$work/lines.out" '^#0 .*main.* at .*shop.slop:40'
check "what's generated is stepped over" has_not "$work/lines.out" 'sloppy\.[ch]\|sloppy-generated\|in sl_\|in list_\|in drop_'

session closure "$work/shop" 'break shop.slop:45' 'run' 'next' 'backtrace'
check "a breakpoint in a closure is hit" has "$work/closure.out" 'Breakpoint 1, .* at .*shop.slop:45'
check "and next stays in it" has "$work/closure.out" '^46[[:space:]].*twice + n'
check "and the backtrace goes back to where it was called" has "$work/closure.out" '^#[0-9]* .*main.* at .*shop.slop:44'

session locals "$work/shop" 'break shop.slop:16' 'break shop.slop:46' 'break shop.slop:48' 'run' 'info locals' 'continue' 'info locals' 'continue' 'continue' 'info locals'
check "a parameter has its name" has "$work/locals.out" 'Breakpoint 1, .*total.* (lines=\['
check "a local has its name and value" has "$work/locals.out" '^sum = 5$'
check "a closure's local too" has "$work/locals.out" '^twice = 4$'
check "and the rest of main's" has "$work/locals.out" '^ratio = 1.5$'
check "temporaries are hidden" has_not "$work/locals.out" '^[a-z]*[0-9][0-9]* = \|^sl_'

# Values, as the language writes them, from the script the program carries. The same output as above, and what `print` says of one before it's moved.
shows() { check "$1 is shown as the language writes it" grep -qxF -- "$2" "$work/locals.out"; }
shows "a string" 'name = "Ada"'
shows "a type of one value" 'id = UserId(7)'
shows "a variant with fields, and a list inside it by its length" 'order = Order.Draft { id: 3, lines: [..2] }'
shows "another variant" 'paid = Order.Paid { id: 4, cents: 250 }'
shows "a variant that holds nothing" 'gone = Order.Cancelled'
shows "None" 'nick = None'
shows "Some" 'some = Some(5)'
shows "a Map" 'ages = {"ada": 36, "bob": 41}'
shows "a Set" 'seen = {1, 2}'
shows "a Duration" 'wait = Duration(1.5s)'
shows "a date" 'day = PlainDate(2026-11-03)'
shows "Ok" 'age = Ok(41)'
shows "Err" 'bad = Err(Error("`x` isn'"'"'t a number"))'
shows "a bool" 'ok = true'
shows "Bytes" 'raw = <2 bytes: 68 69>'
shows "a List of numbers" 'doubled = [9, 11]'
shows "what a last use moved out" 'lines = <moved, or not set yet>'
shows "what a closure captured" 'env = { n: 5 }'
session values "$work/shop" 'break shop.slop:30' 'break shop.slop:46' 'run' 'print lines' 'print *lines' 'print paid' 'print $sl(lines, 1, "sku")' 'print $sl(order, "lines", 0, "qty")' 'continue' 'backtrace'
check "a List of records is written out" grep -qxF -- '$1 = [Line { sku: "apple", qty: 2 }, Line { sku: "pear", qty: 3 }]' "$work/values.out"
check "and so is what it points at" grep -qxF -- '$2 = [Line { sku: "apple", qty: 2 }, Line { sku: "pear", qty: 3 }]' "$work/values.out"
check "a local that has no value yet says so, or is whatever was there" grep -q '^\$3 = ' "$work/values.out"
check "a part of a value can be asked for by its name in the source" grep -qxF -- '$4 = "pear"' "$work/values.out"
check "through a variant and a list" grep -qxF -- '$5 = 2' "$work/values.out"
check "a backtrace has the names functions have in the source" has "$work/values.out" '^#0  closure in main (.*line=Line { sku: "apple", qty: 2 }) at .*shop.slop:46'
# By what's shown, not by number: a strict build's hidden adapters still count, so its frames are numbered past them.
check "and the frame that only passes a call on is left out" is_one "$(grep -c '^#[0-9]*  *0x[0-9a-f]* in main ([^)]' "$work/values.out")"

# Tasks have stacks of their own, and one that waits gives way to the others. Stepping over that comes back in the same task, at the next line, and a panic stops at
# `sl_print_trace`, which every panic calls once it's said why, with the line that panicked a few frames up.
"$sloppy" build -g -o "$work/tasks" tests/debug/tasks.slop || { fail "tasks.slop builds with -g"; finish_tests; }
session tasks "$work/tasks" 'tbreak tasks.slop:8' 'break sl_print_trace' 'run x' 'info locals' 'next' 'info locals' 'continue' 'backtrace'
check "a breakpoint in a task is hit" has "$work/tasks.out" 'Temporary breakpoint 1, .*worker.* (.*n=1) at .*tasks.slop:8'
check "next over a task's wait lands on its next line" has "$work/tasks.out" '^9[[:space:]].*results.send(value)'
check "and it's the same task, with its own locals" test "$(grep -c '^value = 1$' "$work/tasks.out")" -eq 2
check "a panic stops at sl_print_trace" has "$work/tasks.out" 'Breakpoint 2, .* in sl_print_trace ()'
check "and the backtrace has the line that panicked" has "$work/tasks.out" '^#[0-9]* .* in boom (n=3) at .*tasks.slop:14'

session bytes "$work/tasks" 'break tasks.slop:41' 'run x y' 'continue' 'print i' 'break sl_print_trace' 'continue' 'backtrace'
check "a breakpoint on a byte read sees the failing index too" has "$work/bytes.out" '^\$1 = 1$'
check "the panic points at the read, not the last line in the loop" has "$work/bytes.out" '^#[0-9]* .*main.* at .*tasks.slop:41'

# `sloppy debug`, which builds with -g and starts the debugger with the program trusted. What it's told to run here is gdb reading its commands from a file.
commands() { # a file, then gdb's commands
    local file=$work/$1.gdb
    shift
    printf '%s\n' 'set debuginfod enabled off' 'set style enabled off' 'set confirm off' "$@" >"$file"
}
commands front 'break shop.slop:16' 'run' 'print sum' 'print lines'
SLOPPY_DEBUGGER="gdb -q -nx -batch -x $work/front.gdb" timeout -k 5 120 "$sloppy" debug tests/debug/shop.slop one two >"$work/front.out" 2>&1 </dev/null
check "sloppy debug stops at a breakpoint" has "$work/front.out" 'Breakpoint 1, .*total.* at .*shop.slop:16'
check "with the program's values shown as the language writes them" has "$work/front.out" '^\$2 = \[Line { sku: "apple", qty: 2 }, Line { sku: "pear", qty: 3 }\]'

# A program that's already running. Linux only lets a debugger attach to what it started, unless `kernel.yama.ptrace_scope` is 0, so the program is started by what
# then becomes the debugger. It's killed from inside, so nothing is left.
"$sloppy" build -g -o "$work/waits" tests/debug/waits.slop || { fail "waits.slop builds with -g"; finish_tests; }
commands attach 'break waits.slop:5' 'continue' 'print next > 0' 'backtrace' 'kill'
# `sloppy debug --pid` reads which program it is from /proc, so it's started once the child is that program and no longer the shell that forked it, which on a
# loaded machine can take a while.
SLOPPY_DEBUGGER="gdb -q -nx -batch -x $work/attach.gdb" timeout -k 5 60 bash -c '"$1" </dev/null >/dev/null 2>&1 & echo $! >"$3"
    until [ "$(readlink "/proc/$!/exe")" = "$(realpath "$1")" ] || ! kill -0 $! 2>/dev/null; do sleep 0.01; done
    exec "$2" debug --pid $!' _ "$work/waits" "$sloppy" "$work/waits.pid" >"$work/attach.out" 2>&1 </dev/null
kill "$(cat "$work/waits.pid")" 2>/dev/null
check "attaching: a breakpoint on a line is hit in a program that was already running" has "$work/attach.out" 'Breakpoint 1, .*tick.* (count=.*) at .*waits.slop:5'
check "attaching: a local can be read" has "$work/attach.out" '^\$1 = 1$'
check "attaching: the backtrace goes back to main" has "$work/attach.out" '^#1 .* main () at .*waits.slop:11'

# A program on another machine is reached through gdbserver, with the same build here for the debugger to read. This is gdbserver on this machine, over a pipe, which
# is the same conversation without a port to choose.
if command -v gdbserver >/dev/null; then
    commands remote 'break waits.slop:5' 'continue' 'print next > 0' 'backtrace' 'kill'
    SLOPPY_DEBUGGER="gdb -q -nx -batch -x $work/remote.gdb" timeout -k 5 60 "$sloppy" debug --remote "| gdbserver --once - $work/waits" "$work/waits" >"$work/remote.out" 2>&1 </dev/null
    check "remote: a breakpoint on a line is hit" has "$work/remote.out" 'Breakpoint 1, .*tick.* (count=.*) at .*waits.slop:5'
    check "remote: a local can be read" has "$work/remote.out" '^\$1 = 1$'
    check "remote: the backtrace goes back to main" has "$work/remote.out" '^#1 .* main () at .*waits.slop:11'
else
    skip "debugging through gdbserver, which isn't installed"
fi

# What an editor sees: gdb speaking the Debug Adapter Protocol, started and told what the VS Code extension starts and tells it. gdb has that from version 14.
if command -v python3 >/dev/null && [ "$(gdb --version | sed -n '1s/.* \([0-9][0-9]*\)\..*/\1/p')" -ge 14 ]; then
    timeout -k 5 60 python3 tests/debug/dap.py "$work/shop" tests/debug/shop.slop 48 >"$work/dap.out" 2>&1 </dev/null
    check "an editor's breakpoint on a line is hit" has "$work/dap.out" '^stopped: breakpoint$'
    check "an editor's stack has the function's name, file and line" has "$work/dap.out" '^frame: main at shop.slop:48$'
    check "an editor's locals are shown as the language writes them" has "$work/dap.out" '^Locals: order = Order.Draft { id: 3, lines: \[..2\] }$'
    check "and open into their fields" has "$work/dap.out" '^  order.lines = \[Line { sku: "apple", qty: 2 }, Line { sku: "pear", qty: 3 }\]$'
    check "and a Map into its keys" has "$work/dap.out" '^  ages.\["ada"\] = 36$'
    check "and a variant into what it holds, by place" has "$work/dap.out" '^  some.0 = 5$'
    check "an editor's step goes to the next line" has "$work/dap.out" '^after next: shop.slop:49$'
    if command -v gdbserver >/dev/null; then
        timeout -k 5 60 python3 tests/debug/dap.py "$work/waits" tests/debug/waits.slop 5 "| gdbserver --once - $work/waits" >"$work/dap_remote.out" 2>&1 </dev/null
        check "an editor attaches to a program under gdbserver, and stops on a line" has "$work/dap_remote.out" '^frame: tick at waits.slop:5$'
    fi
else
    skip "debugging as an editor does, which needs python3 and gdb 14 or later"
fi

finish_tests
