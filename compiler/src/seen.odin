#+build !wasi
package sloppy

import "base:runtime"
import chash "core:crypto/hash"
import "core:encoding/hex"
import "core:fmt"
import "core:io"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"

// For this repository's tests, which leave a step out while every answer the compiler gives it is the one it gave when the step last passed: see
// tests/unchanged.sh. Only a compiler with debug information has any of this, as the tests' has, and a released one doesn't.
//
// With SLOPPY_TEST_SEEN=DIR, each run of the compiler leaves a file in DIR with what it was asked and what it answered. That's entries of `KIND LENGTH`, a
// newline, that many bytes and a newline:
//
//   root     the repository's folder
//   dir      where it ran
//   arg      each argument, the compiler's own name first
//   set      `NAME=VALUE` for what the step's script set or changed, next to what process SLOPPY_TEST_SEEN_FROM, which is the step, was started with
//   unset    the name of what it took away
//   source   a file it read in `compiler/build`, where the tests' scripts write theirs, and then
//   text     what was in it
//   said     what it wrote to stdout or stderr, until the program it built ran
//   built    a hash of that program
//   left     the exit code, where there was a mistake
//   took     how many milliseconds until then
//
// What can't be asked again has its reason in DIR/never instead.
//
// `sloppy __again JOBS DIR PASS` asks it all again, where PASS is a directory of those files, until an answer is another, which it says. It writes in DIR. The
// repository has to be in the same folder as it was, as a program has the whole paths of its files in it. Each question is a run of this compiler with
// SLOPPY_TEST_ANSWER=FILE, which puts what it says and what it built there, and ends before the program would run.
SEEN :: ODIN_DEBUG && ODIN_OS == .Linux
SEEN_AGAIN_COMMAND :: "__again"
SEEN_ASK_COMMAND :: "__ask"

@(private = "file")
seen_to: posix.FD = -1
@(private = "file")
seen_answer: string // in a run that only answers, where to
@(private = "file")
seen_stream: os.File_Stream_Proc
@(private = "file")
seen_since: time.Tick

// As `main` starts.
seen_start :: proc(args: []string) {
	when SEEN {
		if len(args) > 0 && (args[0] == SEEN_AGAIN_COMMAND || args[0] == SEEN_ASK_COMMAND) do return
		dir := os.get_env("SLOPPY_TEST_SEEN", context.allocator)
		if answer := os.get_env("SLOPPY_TEST_ANSWER", context.allocator); answer != "" {
			// What this starts of itself has answers of its own.
			posix.unsetenv("SLOPPY_TEST_ANSWER")
			seen_answer = answer
			seen_open(answer)
		} else if dir != "" {
			// Its number, and when it started, as a run can have the number of one that's gone. One that starts over keeps both, and so writes its file again.
			stat, _ := os.read_entire_file("/proc/self/stat", context.allocator)
			fields := strings.fields(string(stat)[strings.last_index_byte(string(stat), ')') + 1:])
			if len(fields) < 20 do return
			seen_open(fmt.aprintf("%s/%d-%s", dir, posix.getpid(), fields[19]))
			seen_question()
			if len(args) == 0 || !slice.contains([]string{"build", "run", "test", "check"}, args[0]) do seen_never("it isn't a build, a run, a test or a check")
			if slice.contains(args, "--watch") do seen_never("it watches")
			// Who reads what it says can have seen enough, as `grep -q` has at its first match. That's not to end it before it has an exit code. A program it
			// starts has none of this.
			posix.signal(.SIGPIPE, proc "c" (_: posix.Signal) {})
		}
		if seen_to < 0 do return
		seen_since = time.tick_now()
		seen_stream = os.stdout.stream.procedure
		os.stdout.stream.procedure = seen_say
		os.stderr.stream.procedure = seen_say
	}
}

// Whether what's read is wanted, for `note_input`.
seen_on :: proc() -> bool {
	return seen_to >= 0
}

// Where a build writes its program, which one that only answers keeps to itself.
seen_output :: proc(output: string) -> string {
	return seen_answer != "" ? fmt.aprintf("%s.program", seen_answer) : output
}

// Once the program is built, and before it's run.
seen_built :: proc(program: string) {
	if seen_to < 0 do return
	seen_took()
	seen_note("built", program_hash(program))
	posix.close(seen_to)
	seen_to = -1
	if seen_answer != "" {
		os.remove(program)
		leave(0)
	}
}

// As it ends, if it does by `leave`.
seen_left :: proc(code: int) {
	if seen_to < 0 do return
	seen_took()
	seen_note("left", fmt.tprint(code))
}

@(private = "file")
seen_took :: proc() {
	seen_note("took", fmt.tprint(i64(time.duration_milliseconds(time.tick_since(seen_since)))))
}

// What was asked can't be asked again, as its answer isn't only what was said and built.
seen_never :: proc(why: string) {
	if seen_to < 0 || seen_answer != "" do return
	file, err := os.open(fmt.tprintf("%s/never", os.get_env("SLOPPY_TEST_SEEN", context.temp_allocator)), {.Write, .Create, .Append}, os.Permissions_Read_Write_All)
	if err != nil do return
	fmt.fprintfln(file, "`%s`: %s", strings.join(os.args, " ", context.temp_allocator), why)
	os.close(file)
}

// A file the compiler read. One of the repository's own is there to be read again. What a script wrote in `compiler/build` may not be, so that's kept, and from
// anywhere else it would be someone's own file.
seen_source :: proc(path: string) {
	if seen_to < 0 || seen_answer != "" do return
	whole, err := absolute_path(path, context.allocator)
	if err != nil do return
	if !seen_written(whole, seen_root()) {
		if !strings.has_prefix(whole, fmt.tprintf("%s/", seen_root())) do seen_never(fmt.tprintf("it read %s, which isn't in the repository", whole))
		return
	}
	text, read_err := os.read_entire_file(whole, context.allocator)
	if read_err != nil do return
	seen_note("source", whole)
	seen_note("text", string(text))
}

@(private = "file")
seen_written :: proc(path, root: string) -> bool {
	return root != "" && strings.has_prefix(path, fmt.tprintf("%s/compiler/build/", root)) && !strings.contains(path, "/../")
}

@(private = "file")
seen_open :: proc(path: string) {
	seen_to = posix.open(strings.clone_to_cstring(path, context.temp_allocator), {.WRONLY, .CREAT, .TRUNC, .APPEND, .CLOEXEC}, {.IRUSR, .IWUSR})
}

@(private = "file")
seen_note :: proc(kind, what: string) {
	if seen_to < 0 do return
	entry := fmt.tprintf("%s %d\n%s\n", kind, len(what), what)
	for len(entry) > 0 {
		wrote := posix.write(seen_to, raw_data(entry), uint(len(entry)))
		if wrote < 0 && posix.errno() == .EINTR do continue
		if wrote <= 0 do break
		entry = entry[wrote:]
	}
}

@(private = "file")
seen_say :: proc(file: rawptr, mode: os.File_Stream_Mode, p: []byte, offset: i64, whence: io.Seek_From, allocator: runtime.Allocator) -> (n: i64, err: os.Error) {
	if mode == .Write do seen_note("said", string(p))
	return seen_stream(file, mode, p, offset, whence, allocator)
}

// The repository this compiler was built in: it's compiler/build/sloppy there.
@(private = "file")
seen_root :: proc() -> string {
	@(static) root: string
	if root == "" {
		self, err := os.get_executable_path(context.allocator)
		if err == nil do root = filepath.dir(filepath.dir(filepath.dir(self)))
	}
	return root
}

@(private = "file")
seen_question :: proc() {
	seen_note("root", seen_root())
	here, _ := os.get_working_directory(context.allocator)
	seen_note("dir", here)
	for arg in os.args do seen_note("arg", arg)
	// What the step was started with isn't written anywhere, as some of it can be secret.
	given: map[string]string
	text, err := os.read_entire_file(fmt.tprintf("/proc/%s/environ", os.get_env("SLOPPY_TEST_SEEN_FROM", context.allocator)), context.allocator)
	if err != nil || len(text) == 0 {
		seen_never("there's no telling what its environment was")
		return
	}
	for line in strings.split(string(text), "\x00") {
		name, _, value := strings.partition(line, "=")
		if name != "" do given[name] = value
	}
	has: map[string]bool
	environ, _ := os.environ(context.allocator)
	for line in environ {
		name, _, value := strings.partition(line, "=")
		has[name] = true
		// Each run has its own of the guard's, the shell sets some, and a build that starts over says so to itself.
		if slice.contains([]string{"SLOPPY_TEST_MARK", "SLOPPY_GUARDED", "SLOPPY_LAB_FROM_SCRATCH", "_", "SHLVL"}, name) do continue
		if was, found := given[name]; !found || was != value do seen_note("set", line)
	}
	for name in given do if !has[name] && name != "_" do seen_note("unset", name)
}

// A hash of what an ELF program is: all but its debug information, which has the folder it was built in, and the linker's build ID, which is of that too. The
// names in the debug information count, of functions and types, in any order, as what they come after moves them. Those of files don't. LLVM's work on a
// function is kept for every program that has it, with the name of the file of the first one.
program_hash :: proc(path: string) -> string {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil do return fmt.aprintf("can't be read: %s", os.error_string(err))
	Section :: struct #packed {
		name, type:                 u32le,
		flags, address, at, length: u64le,
		link, info:                 u32le,
		align, each:                u64le,
	}
	state: chash.Context
	chash.init(&state, .SHA256)
	finish :: proc(state: ^chash.Context) -> string {
		digest: [32]u8
		chash.final(state, digest[:])
		return string(hex.encode(digest[:], context.allocator))
	}
	sections: []Section
	if len(data) >= 64 && string(data[:4]) == "\x7fELF" && data[4] == 2 && data[5] == 1 {
		at := (^u64le)(&data[0x28])^
		count, names := (^u16le)(&data[0x3c])^, (^u16le)(&data[0x3e])^
		if count > 0 && names < count && u64(at) + u64(count) * size_of(Section) <= u64(len(data)) {
			sections = slice.from_ptr((^Section)(&data[at]), int(count))
			for s in sections do if s.type != 8 && u64(s.at) + u64(s.length) > u64(len(data)) do sections = nil
			if sections != nil do chash.update(&state, data[0x10:0x20]) // what it's for, and where it starts
			for s in sections {
				SHT_NOBITS :: 8
				bytes := s.type == SHT_NOBITS ? nil : data[s.at:][:s.length]
				name := string(cstring(&data[u64(sections[names].at) + u64(s.name)]))
				if name == ".note.gnu.build-id" do continue
				if strings.has_prefix(name, ".debug_") {
					if name != ".debug_str" do continue
					words := strings.split(string(bytes), "\x00", context.allocator)
					slice.sort(words)
					for word in words {
						if strings.contains(word, "/") || strings.has_suffix(word, ".slop") do continue
						chash.update(&state, transmute([]u8)fmt.tprintf("%s\x00", word))
					}
					continue
				}
				chash.update(&state, transmute([]u8)fmt.tprintf("%s %x %x %x %x\x00", name, s.type, s.flags, s.flags & 2 != 0 ? s.address : 0, s.length))
				chash.update(&state, bytes)
			}
		}
	}
	if sections == nil do chash.update(&state, data)
	return finish(&state)
}

// One of the files above, read back.
@(private = "file")
Seen :: struct {
	path:             string,
	root, dir:        string,
	args, set, unset: [dynamic]string,
	sources:          [dynamic][2]string, // a file and what's in it
	said:             strings.Builder,
	built, left:      string,
	took:             int,
}

@(private = "file")
seen_read :: proc(path: string) -> (seen: Seen, ok: bool) {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil do return
	seen.path = path
	rest := string(data)
	for rest != "" {
		end := strings.index_byte(rest, '\n')
		if end < 0 do return
		kind, _, length := strings.partition(rest[:end], " ")
		n := strconv.parse_int(length, 10) or_return
		if n < 0 || end + 1 + n + 1 > len(rest) do return
		what := rest[end + 1:][:n]
		rest = rest[end + 1 + n + 1:]
		switch kind {
		case "root": seen.root = what
		case "dir": seen.dir = what
		case "arg": append(&seen.args, what)
		case "set": append(&seen.set, what)
		case "unset": append(&seen.unset, what)
		case "source": append(&seen.sources, [2]string{what, ""})
		case "text": if len(seen.sources) > 0 do seen.sources[len(seen.sources) - 1][1] = what
		case "said": strings.write_string(&seen.said, what)
		case "built": seen.built = what
		case "left": seen.left = what
		case "took": seen.took = strconv.parse_int(what, 10) or_return
		case: return
		}
	}
	return seen, true
}

run_seen_again :: proc(args: []string) -> int {
	jobs, given := 0, false
	if len(args) == 3 do jobs, given = strconv.parse_int(args[0], 10)
	if !given || jobs < 1 {
		fmt.eprintfln("sloppy: `%s` takes how many to ask at once, a directory to write in, and the pass", SEEN_AGAIN_COMMAND)
		return 2
	}
	into, err := absolute_path(args[1], context.allocator)
	if err != nil do return 2
	files, _ := read_directory(args[2], context.allocator)
	asked := make([dynamic]Seen)
	for file in files {
		// A question's name starts with a number. What else is there is the tests'.
		if file.name[0] < '0' || file.name[0] > '9' do continue
		seen, ok := seen_read(file.fullpath)
		if !ok || seen.root != seen_root() {
			fmt.eprintfln("sloppy: %s isn't a question, or not one asked in %s", file.fullpath, seen_root())
			return 2
		}
		append(&asked, seen)
	}
	if len(asked) == 0 {
		fmt.eprintfln("sloppy: %s has no questions", args[2])
		return 2
	}
	// What took least comes first, as a change to what every program has shows in any of them.
	slice.stable_sort_by(asked[:], proc(a, b: Seen) -> bool { return a.took < b.took })
	for next := 0; next < len(asked); {
		// As many as can be asked at once: not two for which a file has to be there as each read it.
		first := next
		as_read := make(map[string]string)
		batch: for ; next < len(asked) && next - first < jobs; next += 1 {
			for source in asked[next].sources do if text, there := as_read[source[0]]; there && text != source[1] do break batch
			for source in asked[next].sources do as_read[source[0]] = source[1]
		}
		together := asked[first:next]
		commands := make([][]string, len(together))
		for seen, i in together do commands[i] = slice.clone([]string{string(self_binary()), SEEN_ASK_COMMAND, seen.path, fmt.aprintf("%s/answer-%d", into, i)})
		differs := false
		for run, i in run_children(commands, capture = true, timeout_seconds = 120) {
			exit_if_told_to_stop()
			file := fmt.tprintf("%s/answer-%d", into, i)
			was := &together[i]
			now, ok := seen_read(file)
			os.remove(file)
			how := ""
			switch {
			case !ok || run.cant_start != "" || run.timed_out || run.code >= 128: how = "crashes the compiler, or takes over two minutes"
			case was.built != "" && now.built == "": how = fmt.tprintf("doesn't build: %s", strings.trim_space(strings.to_string(now.said)))
			case now.built != was.built: how = "builds another program"
			case now.left != was.left: how = "ends with another exit code"
			case strings.to_string(now.said) != strings.to_string(was.said): how = "says something else"
			case: continue
			}
			fmt.eprintfln("%s: `%s` %s", args[2], strings.join(was.args[:], " "), how)
			differs = true
		}
		if differs do return 1
	}
	return 0
}

// Becomes the run of the compiler that a file says there was, to answer only.
run_seen_ask :: proc(args: []string) -> int {
	if len(args) != 2 do return 2
	seen, ok := seen_read(args[0])
	if !ok || seen.root != seen_root() || len(seen.args) == 0 {
		fmt.eprintfln("sloppy: %s isn't a question, or not one asked in %s", args[0], seen_root())
		return 2
	}
	for source in seen.sources {
		if there, err := os.read_entire_file(source[0], context.allocator); err == nil && string(there) == source[1] do continue
		if !seen_written(source[0], seen_root()) do return 2
		make_directories(filepath.dir(source[0]))
		if !try_write_atomic(source[0], source[1]) do return 2
	}
	for name in seen.unset do posix.unsetenv(strings.clone_to_cstring(name))
	for line in seen.set {
		name, _, value := strings.partition(line, "=")
		posix.setenv(strings.clone_to_cstring(name), strings.clone_to_cstring(value), true)
	}
	// The script can have removed where it ran, and where its temporary files went.
	for dir in ([]string{seen.dir, os.get_env("TMPDIR", context.allocator)}) do if seen_written(dir, seen_root()) do make_directories(dir)
	if os.set_working_directory(seen.dir) != nil do return 2
	posix.unsetenv("SLOPPY_TEST_SEEN")
	posix.unsetenv("SLOPPY_TEST_SEEN_FROM")
	posix.setenv("SLOPPY_TEST_ANSWER", strings.clone_to_cstring(args[1]), true)
	argv := make([]cstring, len(seen.args) + 1)
	for arg, i in seen.args do argv[i] = strings.clone_to_cstring(arg)
	posix.execv(self_binary(), raw_data(argv))
	return 2
}
