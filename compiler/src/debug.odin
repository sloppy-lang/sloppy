#+build !wasi
package sloppy

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sys/posix"

/*
`sloppy debug`: a program built for a debugger (`-g`), and a debugger started on it. The debugger is gdb or lldb, as nearly all of one is already there once the C
compiler has written where each instruction came from: what `-g` adds is that those places are lines of `.slop` files, that locals have their names, and, for gdb, a
script inside the program that shows values as the language writes them. gdb only runs that script for a program it's been told to trust, which is what this does,
and why attaching and a program on another machine come through here too:

    sloppy debug PATH [ARGS...]           build it, and start it under the debugger
    sloppy debug --pid PID                a program that's running, built with `-g`
    sloppy debug --remote HOST:PORT FILE  one under `gdbserver` on another machine, where FILE is the same build, here

`SLOPPY_DEBUGGER` names another debugger, or gdb with more arguments, as `SLOPPY_DEBUGGER="gdb -tui"`.
*/

@(private = "file")
find_on_path :: proc(program: string) -> string {
	if strings.contains_rune(program, '/') do return path_exists(program) ? program : ""
	for dir in strings.split(os.get_env("PATH", context.temp_allocator), ":", context.temp_allocator) {
		if dir == "" do continue
		path := fmt.aprintf("%s/%s", dir, program)
		if path_exists(path) do return path
	}
	return ""
}

// The debugger's command, as words, and whether it's lldb, which takes arguments differently and has no script for showing values.
@(private = "file")
debugger :: proc() -> (words: []string, is_lldb: bool) {
	if asked := strings.fields(os.get_env("SLOPPY_DEBUGGER", context.allocator)); len(asked) > 0 {
		path := find_on_path(asked[0])
		if path == "" {
			fmt.eprintfln("sloppy: SLOPPY_DEBUGGER is `%s`, which isn't a program here", asked[0])
			os.exit(1)
		}
		asked[0] = path
		return asked, strings.contains(filepath.base(path), "lldb")
	}
	if path := find_on_path("gdb"); path != "" do return slice.clone([]string{path, "-q"}), false
	if path := find_on_path("lldb"); path != "" {
		fmt.eprintln("sloppy: gdb isn't installed, so this is lldb: lines, stepping and locals' names are the same, and values are shown as C has them")
		return slice.clone([]string{path}), true
	}
	fmt.eprintln("sloppy: `sloppy debug` needs gdb, or lldb, and neither is installed. `sloppy build -g` is the program it would have been given.")
	os.exit(1)
}

@(private = "file")
become :: proc(words: []string) -> int {
	argv := make([]cstring, len(words) + 1)
	for word, i in words do argv[i] = strings.clone_to_cstring(word)
	when ODIN_OS == .Linux do leave_memory()
	posix.execv(argv[0], raw_data(argv))
	fmt.eprintfln("sloppy: can't run %s: %s", words[0], posix.strerror(posix.errno()))
	return 1
}

// gdb only runs a program's embedded script if the program is in a place it's been told is safe to load from.
@(private = "file")
trusting :: proc(command: ^[dynamic]string, binary: string) {
	whole := binary
	if !filepath.is_abs(whole) {
		cwd, _ := os.get_working_directory(context.allocator)
		whole, _ = filepath.clean(fmt.tprintf("%s/%s", cwd, whole), context.allocator)
	}
	append(command, "-iex", fmt.aprintf("add-auto-load-safe-path %s", whole))
}

// Runs the program just built under the debugger, with its arguments.
debug_program :: proc(binary: string, args: []string) -> int {
	words, is_lldb := debugger()
	command := make([dynamic]string)
	append(&command, ..words)
	if is_lldb {
		append(&command, "--", binary)
	} else {
		trusting(&command, binary)
		append(&command, "--args", binary)
	}
	append(&command, ..args)
	set_sloppy_variable()
	return become(command[:])
}

// `sloppy debug --pid PID` and `sloppy debug --remote HOST:PORT FILE`, which build nothing.
debug_running :: proc(args: []string) -> int {
	if len(args) == 2 && args[0] == "--pid" {
		binary, err := os.read_link(fmt.tprintf("/proc/%s/exe", args[1]), context.allocator)
		if err != nil {
			fmt.eprintfln("sloppy: there's no process %s to attach to, or it's someone else's", args[1])
			return 1
		}
		words, is_lldb := debugger()
		command := make([dynamic]string)
		append(&command, ..words)
		if !is_lldb do trusting(&command, binary)
		append(&command, "-p", args[1])
		return become(command[:])
	}
	if len(args) == 3 && args[0] == "--remote" {
		if !path_exists(args[2]) {
			fmt.eprintfln("sloppy: %s isn't here. `--remote` takes the program that's running there, as `sloppy build -g -o` made it, so the debugger knows what's in it.", args[2])
			return 1
		}
		words, is_lldb := debugger()
		command := make([dynamic]string)
		append(&command, words[0])
		// Before anything SLOPPY_DEBUGGER adds, since gdb takes these in the order written, and those commands are meant for the remote program.
		if is_lldb {
			append(&command, args[2], "-o", fmt.aprintf("gdb-remote %s", args[1]))
			append(&command, ..words[1:])
		} else {
			trusting(&command, args[2])
			append(&command, "-ex", fmt.aprintf("target remote %s", args[1]))
			append(&command, ..words[1:])
			append(&command, args[2])
		}
		return become(command[:])
	}
	usage()
}
