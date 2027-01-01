package core

import "../libc"

// With SLOPPY_BACKTRACE set, a panic's message is followed by the functions it came through, by name. Every build that keeps its symbols has this. A release
// only has it if it's built with `-g`, whose `main` calls `sl_trace_use`. It asks `addr2line`, which a program that's ending can afford.

// Every panic calls this after its message, so it's where a debugger stops one.
@(export)
sl_print_trace :: proc "c" () {
	when TRACE do print_trace()
	else do if sl_trace_printer != nil do sl_trace_printer()
}

// Has a release's panics print their trace. Any other program has none of it.
@(export)
sl_trace_use :: proc "c" () {
	when !TRACE do sl_trace_printer = print_trace
}

// Exported only to keep the trace out of the programs that don't use it: of a private variable that's set to one procedure, LLVM would call that directly.
@(export)
sl_trace_printer: proc "contextless" ()

when ODIN_OS == .Linux && !MUSL {
	@(private = "file")
	MOST_FRAMES :: 64

	// What `dl_iterate_phdr` says of each thing that's loaded, as far as it's used here.
	@(private = "file")
	Loaded :: struct {
		base: uintptr,
		name: cstring,
	}

	@(private = "file", default_calling_convention = "c")
	foreign _ {
		backtrace :: proc(frames: [^]uintptr, room: i32) -> i32 ---
		dl_iterate_phdr :: proc(visit: proc "c" (loaded: ^Loaded, size: uint, argument: rawptr) -> i32, argument: rawptr) -> i32 ---
	}

	@(private = "file")
	print_trace :: proc "contextless" () {
		if libc.getenv("SLOPPY_BACKTRACE") == nil do return
		frames: [MOST_FRAMES]uintptr
		count := backtrace(raw_data(frames[:]), len(frames))
		base: uintptr
		first_loaded :: proc "c" (loaded: ^Loaded, size: uint, base: rawptr) -> i32 {
			(^uintptr)(base)^ = loaded.base
			return 1 // the program is the first
		}
		dl_iterate_phdr(first_loaded, &base)
		// The program's own name, as `/proc/self` in what's started would be that.
		own: [4096]u8 = ---
		length := libc.readlink("/proc/self/exe", raw_data(own[:]), len(own))
		if length <= 0 || length == len(own) || libc.memchr(&own, '\'', uint(length)) != nil do return
		// `-i`, as a release build has inlined most of what's interesting.
		command: [len(own) + MOST_FRAMES * 24 + 80]u8 = ---
		used := libc.snprintf(raw_data(command[:]), len(command), "addr2line -f -i -e '%.*s'", i32(length), &own)
		// A frame has where it goes on, which is after the call, so one less is in it.
		for frame in frames[:count] do used += libc.snprintf(raw_data(command[used:]), uint(len(command) - int(used)), " 0x%llx", u64(frame - base - 1))
		// binutils' addr2line complains of DWARF 5's file 0, which clang's line tables use, and answers anyway.
		libc.snprintf(raw_data(command[used:]), uint(len(command) - int(used)), " 2>/dev/null")
		lines := libc.popen(cstring(raw_data(command[:])), "r")
		if lines == nil do return
		defer libc.pclose(lines)
		function: [512]u8 = ---
		place: [1024]u8 = ---
		for {
			name := read_line(function[:], lines) or_break
			print_frame(name, read_line(place[:], lines) or_break)
		}
	}

	@(private = "file")
	read_line :: proc "contextless" (into: []u8, from: ^libc.FILE) -> (line: string, ok: bool) {
		if libc.fgets(raw_data(into), i32(len(into)), from) == nil do return
		line = text_in(cstring(raw_data(into)))
		if length := len(line); length > 0 && line[length - 1] == '\n' do line = line[:length - 1]
		return line, true
	}

	// `fn_123_f_total_lent` is `total`, and a closure's `lambda_fn_123_f_total_4` is one in `total`. What's compiled without C has the source's names in its
	// debug information, `Order.total` and `closure in total`, which addr2line gives with a place in a `.slop` file, or in the prelude for one of its
	// functions. Either is said without the type a method is of. The rest is the runtime's or C's, which has nothing to do with what the program was doing.
	@(private = "file")
	print_frame :: proc "contextless" (function, place: string) {
		name := function
		closure: bool
		if at := index_in(function, "_f_"); at >= 0 {
			name = without_end(function[at + 3:], "_lent")
			if closure = starts_with(function, "lambda_"); closure {
				for len(name) > 0 && name[len(name) - 1] >= '0' && name[len(name) - 1] <= '9' do name = name[:len(name) - 1]
				name = without_end(name, "_")
			}
		} else {
			if index_in(place, ".slop:") < 0 && index_in(place, "<prelude>:") < 0 do return
			IN :: "closure in "
			if closure = starts_with(function, IN); closure do name = function[len(IN):]
			name = name[last_of(name, '.') + 1:]
		}
		libc.fprintf(libc.stderr, "  in %s%.*s\n", cstring("a closure in " if closure else ""), i32(len(name)), raw_data(name))
	}
} else {
	// musl has no `backtrace`.
	@(private = "file")
	print_trace :: proc "contextless" () {}
	_ :: libc
}
