#+build linux
// Makes random modules, has writers write them, runs what they wrote, and says where a function did something else than kit/lab.h says it does.
//
//	lab-random [OPTION...] [MODULE...]
//
//	--kit KIT             whose native.so and llvm.so are the writers: build/kit if nothing's said
//	--ways WAY,...        native and llvm0 (debug builds), native-release and llvm (releases), and those --way names. All for the target if nothing's said
//	--way NAME=SO[:ENTRY] another writer, by lab_emit or the entry that's named. One that ends in _parts has the module written in 4 parts
//	--opt PASS,...        has our optimizer go over each module with these passes (opt/passes.odin) before it's written, or with `read` and no more. And there's
//	                      one more way, `opt`, that no writer has a part in: the interpreter runs what came of it. It's the only way unless --ways names others.
//	                      A native release always runs its own passes, so it can't take --opt
//	--set NAME=VALUE      a variable that the writers read, as LAB_LLVM_RELEASE_PIPELINE. One that a writer doesn't know is refused, also where it was set before
//	--seeds FROM-TO       these modules. If nothing's said it's from 0 on, or from what --from says, for --seconds (50)
//	--jobs N              how many at once: 6
//	--functions N, --size N   how many functions a module has (32), and about how many instructions each (60)
//	--inputs N            how often each function is run, each time with other arguments and memory: 16
//	--today               only what the compiler makes today
//	--target TRIPLE, --runner COMMAND   for another machine: how lab-runner is run there, as `qemu-aarch64 lab-runner-arm64`
//	--out DIR             where a module that fails goes: lab-random-out
//	--most N              how many failures to stop after: 5
//	--as-is               doesn't make a module that fails smaller
//	--needed              something besides a module's functions refers to every one of them. Without this nothing does to one of three, by its name (data.odin),
//	                      so a release leaves that one out if it can, and it isn't run
//	--smaller SECONDS     how long it may take over that: 20
//
// With a MODULE, which has to be one of its own that --out kept, it's that one and no random ones.
//
// The interpreter is what a function is held to (interpret.odin), and not another writer, so it says which of two is wrong. A run that does something undefined,
// or that takes too long, counts for nothing. Exits with 1 if anything failed, and with 2 if it couldn't be tried.
package main

import "core:c/libc"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/linux"
import "core:sys/posix"
import "core:time"
import lab "../"
import opt "../../"

// A real build writes several parts. LLVM can then agree on calls between parts and copy small functions across them.
PARTS :: 4

Way :: struct {
	name, path, entry: string,
	writer:            lab.Writer, // none for `opt`
	by_passes:         bool, // that's `opt`
	told:              bool, // it's told of the object with the data beside the module, as a build tells it of what else is linked
	llvm, own_passes:  bool,
}

Options :: struct {
	kit, target, out: string,
	temp:             string,
	optimized:        bool,
	passes:           []^opt.Pass,
	said_passes:      string,
	runner:           []string, // the command
	wanted, modules:  [dynamic]string,
	settings:         map[string]bool, // the variables for a writer that are set
	ways:             [dynamic]Way,
	from, to:         u64,
	jobs, inputs:     int,
	most:             int,
	seconds, smaller: f64,
	as_is, needed:    bool,
	how:              lab.Making,
}
options := Options{kit = "build/kit", out = "lab-random-out", to = max(u64), jobs = 6, inputs = 16, most = 5, seconds = 50, smaller = 20, how = lab.MAKING}

MOST_JOBS, MOST_WAYS :: 64, 16

// What the workers count together, and where each is.
Counts :: struct {
	next, modules, functions, instructions, runs, left_out: u64,
	ran:                                                    [MOST_WAYS]u64,
	failures:                                               int,
	at:                                                     [MOST_JOBS]u64,
}
counts: ^Counts
began: time.Tick

// Ends this process over what's wrong with how it was started or with the machine, and not with a module.
fail :: proc(format: string, args: ..any) -> ! {
	fmt.eprint("lab-random: ")
	fmt.eprintfln(format, ..args)
	os.exit(2)
}

// In one piece, so that what two workers say doesn't mix.
say :: proc(format: string, args: ..any) {
	text := fmt.aprintfln(format, ..args)
	_, _ = os.write_string(os.stdout, text)
}

// Memory that what's forked from here has too.
shared :: proc($T: typeid, count: int) -> []T {
	at, err := linux.mmap(0, uint(max(count, 1) * size_of(T)), {.READ, .WRITE}, {.SHARED, .ANONYMOUS})
	if err != nil do fail("no memory: %v", err)
	return ([^]T)(at)[:count]
}

free_shared :: proc(memory: []$T) {
	_ = linux.munmap(raw_data(memory), uint(len(memory) * size_of(T)))
}

// A process of its own that ends when this one does. True in that one.
fork :: proc() -> (pid: posix.pid_t, is_child: bool) {
	PR_SET_PDEATHSIG :: 1
	parent := posix.getpid()
	pid = posix.fork()
	if pid < 0 do fail("fork: %s", posix.strerror())
	if pid > 0 do return pid, false
	_ = linux.prctl(PR_SET_PDEATHSIG, uint(posix.Signal.SIGKILL), 0, 0, 0)
	if posix.getppid() != parent do posix._exit(1)
	return 0, true
}

wait_for :: proc(pid: posix.pid_t) -> (status: i32) {
	for posix.waitpid(pid, &status, {}) < 0 do if posix.errno() != .EINTR do fail("waitpid: %s", posix.strerror())
	return status
}

// A writer says nothing of a variable that it doesn't know, and writes what it would without. Then nothing fails, and nothing of what was asked for was tried.
// So each has to be in the writer by its name. The two entries in native.so have different controls. LAB_OPT itself is for the compiler.
check_settings :: proc() {
	for name in options.settings {
		read := false
		for way in options.ways {
			if way.by_passes || !way.llvm && strings.has_prefix(name, "LAB_LLVM_") do continue
			if strings.has_prefix(name, "LAB_OPT") && !(way.own_passes && name == "LAB_OPT_CHECK") do continue
			if !way.own_passes && strings.has_prefix(name, "LAB_X64_") do continue
			bytes, err := os.read_entire_file(way.path, context.allocator)
			if err != nil do fail("can't read %s", way.path)
			defer delete(bytes)
			if !strings.contains(string(bytes), fmt.aprintf("%s\x00", name)) do fail("%s doesn't know %s, and would write what it does without", way.path, name)
			read = true
		}
		if !read do fail("nothing here reads %s", name)
	}
}

load_ways :: proc() {
	all: [dynamic]Way
	llvm := fmt.aprintf("%s/llvm.so", options.kit)
	native := fmt.aprintf("%s/native.so", options.kit)
	append(&all, Way{name = "native", path = native, entry = "lab_emit"}, Way{name = "native-release", path = native, entry = "lab_emit_release_parts"})
	append(&all, Way{name = "llvm0", path = llvm, entry = "lab_emit_debug_parts"}, Way{name = "llvm", path = llvm, entry = "lab_emit_release_parts"})
	append(&all, ..options.ways[:])
	if options.optimized {
		append(&all, Way{name = "opt", by_passes = true})
		if len(options.wanted) == 0 do append(&options.wanted, "opt")
	}
	clear(&options.ways)
	for &way in all {
		named := slice.contains(options.wanted[:], way.name)
		if len(options.wanted) > 0 && !named do continue
		if way.name == "native-release" && options.how.arm64 && !named do continue // it writes only debug builds for ARM64
		if !way.by_passes {
			writer, problem := lab.open_writer(way.path, options.target)
			if why, wrong := problem.?; wrong do fail("%s", why)
			if !lab.has_entry(writer, way.entry) do fail("%s has no %s", way.path, way.entry)
			way.writer = writer
			way.llvm = lab.has_entry(writer, "lab_prepare_runtime")
			way.own_passes = strings.contains(way.entry, "release") && lab.has_entry(writer, "lab_release_passes")
			if way.own_passes && options.optimized do fail("%s runs its own passes and doesn't take --opt", way.name)
			if with := fmt.aprintf("%s_with", way.entry); strings.has_suffix(way.entry, "_parts") && lab.has_entry(writer, with) do way.entry = with
			way.told = strings.has_suffix(way.entry, "_parts_with")
		}
		append(&options.ways, way)
	}
	for name in options.wanted {
		found := false
		for way in options.ways do found ||= way.name == name
		if !found do fail("no way %s", name)
	}
	if len(options.ways) == 0 || len(options.ways) > MOST_WAYS do fail("no writer, or too many")
}

// Whether a way is given a Cas. Not one where LLVM writes ARM64 without optimizing. LLVM 22.1.8 has a Cas there as one instruction until late, and doesn't know
// that it changes the flags, so a branch after it can go by those in place of what was compared before it. sloppy-dev keeps the case in
// spikes/speed-lab/ir/native58/arm64-cas. The compiler makes no Cas today, so nothing goes around that.
takes_cas :: proc(way: Way) -> bool {
	return !options.how.arm64 || way.by_passes || strings.contains(way.entry, "release")
}

// And whether it's given what goes beyond a thing by the address of that. Of a read of what comes after some data LLVM knows how much there is, and that nobody
// reads any further. And a sum that starts with the address of a room or a symbol is only something in that to its instruction selection, also where it's all
// done in numbers. So a load of another room or symbol gives what was there before a write by such a sum, though the sum comes to that very place. sloppy-dev
// keeps the case in spikes/speed-lab/ir/native58/llvm-frame. No program counts one thing's address from another's.
goes_beyond :: proc(way: Way) -> bool {
	return !way.llvm
}

read_options :: proc() {
	after :: proc(at: ^int) -> string {
		if at^ + 1 >= len(os.args) do fail("%s what?", os.args[at^])
		at^ += 1
		return os.args[at^]
	}
	number :: proc(at: ^int, least, most: f64) -> f64 {
		option := os.args[at^]
		text := after(at)
		n, is := strconv.parse_f64(text)
		if !is || !(n >= least && n <= most) do fail("%s %s: that can't be", option, text)
		return n
	}
	split :: proc(text, by: string) -> (parts: [dynamic]string) {
		rest := text
		for part in strings.split_iterator(&rest, by) do if part != "" do append(&parts, part)
		return
	}
	runner := ""
	for i := 1; i < len(os.args); i += 1 {
		word := os.args[i]
		switch word {
		case "--kit": options.kit = after(&i)
		case "--ways": options.wanted = split(after(&i), ",")
		case "--way":
			name, is, rest := strings.partition(after(&i), "=")
			if name == "" || is == "" do fail("--way NAME=SO[:ENTRY]")
			path, _, entry := strings.partition(rest, ":")
			append(&options.ways, Way{name = name, path = path, entry = entry == "" ? "lab_emit" : entry})
		case "--opt":
			options.optimized, options.said_passes = true, after(&i)
			passes, problem := opt.passes_named(options.said_passes)
			if why, wrong := problem.?; wrong do fail("%s", why)
			options.passes = passes
		case "--set":
			name, is, value := strings.partition(after(&i), "=")
			if name == "" || is == "" do fail("--set NAME=VALUE")
			_ = os.set_env(name, value)
			if strings.has_prefix(name, "LAB_") do options.settings[name] = true
		case "--seeds":
			text := after(&i)
			first, is, last := strings.partition(text, "-")
			from, from_fine := strconv.parse_u64(first, 10)
			to, to_fine := strconv.parse_u64(last, 10)
			if is == "" do to, to_fine = from + 1, true
			if !from_fine || !to_fine || to <= from do fail("--seeds FROM-TO")
			options.from, options.to = from, to
		case "--from": options.from = u64(number(&i, 0, 1e18))
		case "--seconds": options.seconds = number(&i, 0, 1e6)
		case "--jobs": options.jobs = int(number(&i, 1, MOST_JOBS))
		case "--functions": options.how.functions = type_of(options.how.functions)(number(&i, 1, 1000))
		case "--size": options.how.size = type_of(options.how.size)(number(&i, 1, 1000))
		case "--inputs": options.inputs = int(number(&i, 1, 1000))
		case "--today": options.how.today = true
		case "--target": options.target = after(&i)
		case "--runner": runner = after(&i)
		case "--out": options.out = after(&i)
		case "--most": options.most = int(number(&i, 1, 1e6))
		case "--as-is": options.as_is = true
		case "--needed": options.needed = true
		case "--smaller": options.smaller = number(&i, 0, 1e6)
		case:
			if strings.has_prefix(word, "--") do fail("%s isn't an option: the start of opt/lab/random/main.odin has them", word)
			append(&options.modules, word)
		}
	}
	for entry in os.environ(context.allocator) or_else nil {
		name, _, _ := strings.partition(entry, "=")
		if strings.has_prefix(name, "LAB_LLVM_") || strings.has_prefix(name, "LAB_X64_") || strings.has_prefix(name, "LAB_OPT") do options.settings[name] = true
	}
	delete_key(&options.settings, "LAB_LLVM_THREADS") // which `main` sets
	delete_key(&options.settings, "LAB_X64_THREADS")
	delete_key(&options.settings, "LAB_LLVM_PRUNE") // which test.sh sets, and says what stays in the cache and nothing of what's written
	options.how.arm64 = strings.has_prefix(options.target, "aarch64")
	if runner == "" {
		self, err := os.get_executable_directory(context.allocator)
		if err != nil do fail("where is lab-runner? %s", os.error_string(err))
		options.runner = make([]string, 1)
		options.runner[0] = fmt.aprintf("%s/lab-runner", self)
	} else {
		options.runner = split(runner, " ")[:]
	}
	if err := os.make_directory_all(options.out); err != nil && !os.is_dir(options.out) do fail("%s: %s", options.out, os.error_string(err))
}

// Ends the workers, and with them all they started.
workers: [dynamic]posix.pid_t
on_signal :: proc "c" (signal: i32) {
	for pid in workers do posix.kill(pid, .SIGKILL)
	libc.signal(signal, auto_cast libc.SIG_DFL)
	libc.raise(signal)
}
ENDING :: [?]i32{i32(posix.Signal.SIGTERM), i32(posix.Signal.SIGINT), i32(posix.Signal.SIGHUP)}

run :: proc() -> (status: int) {
	began = time.tick_now()
	counts.next = options.from
	broken := false
	if len(options.modules) > 0 {
		worker := new_worker(0)
		ways := make([]int, len(options.ways))
		for &way, i in ways do way = i
		for path in options.modules {
			file: opt.Module_File
			if why, wrong := opt.load_module(path, &file).?; wrong do fail("%s", why)
			defer opt.arena_clear(&file.arena)
			// It was run with the inputs its number says.
			name := filepath.base(path)
			digits := 0
			for digits < len(name) && name[digits] >= '0' && name[digits] <= '9' do digits += 1
			seed, _ := strconv.parse_u64(name[:digits], 10)
			name, _, _ = strings.partition(name, ".")
			try(worker, seed, fmt.aprintf("%s-again", name), &file.module, {today = options.how.today, written = !options.how.today}, ways)
		}
		end_runner(&worker.runner)
	} else {
		for number in 0 ..< options.jobs {
			pid, is_child := fork()
			if is_child {
				for signal in ENDING do libc.signal(signal, auto_cast libc.SIG_DFL)
				worker := new_worker(number)
				work(worker)
				end_runner(&worker.runner)
				posix._exit(0)
			}
			append(&workers, pid)
		}
		for pid, number in workers {
			ended := wait_for(pid)
			if posix.WIFEXITED(ended) && posix.WEXITSTATUS(ended) == 0 do continue
			broken = true
			if posix.WIFEXITED(ended) && posix.WEXITSTATUS(ended) == 2 do continue // and `fail` has said why
			say("a worker ended by itself at seed %d, which is a mistake in lab-random", counts.at[number])
		}
	}
	c := counts^
	say("%d modules from seed %d on, %d functions of %.0f instructions, %d runs, %.2f%% of them left out, in %.1f s", c.modules, options.from, c.functions,
		c.functions > 0 ? f64(c.instructions) / f64(c.functions) : 0, c.runs, c.runs > 0 ? 100 * f64(c.left_out) / f64(c.runs) : 0, time.duration_seconds(time.tick_since(began)))
	for way, i in options.ways do say("  %s: %d runs looked at", way.name, c.ran[i])
	if c.failures > 0 do say("%d failed", c.failures)
	else do say(broken ? "none failed, but not all of it was tried" : "none failed")
	return broken ? 2 : c.failures > 0 ? 1 : 0
}

main :: proc() {
	libc.signal(i32(posix.Signal.SIGPIPE), auto_cast libc.SIG_IGN)
	if os.get_env("LAB_LLVM_THREADS", context.allocator) == "" do _ = os.set_env("LAB_LLVM_THREADS", "1") // there's a process for each of the jobs already
	if os.get_env("LAB_X64_THREADS", context.allocator) == "" do _ = os.set_env("LAB_X64_THREADS", "1")
	opt.effects_elsewhere = lab.effects_by_name
	read_options()
	load_ways()
	check_settings()
	for way in options.ways do if !way.by_passes {
		runner: Runner
		begin_runner(&runner)
		end_runner(&runner)
		break
	}
	counts = &shared(Counts, 1)[0]
	temp, err := os.make_directory_temp("", "lab-random-*", context.allocator)
	if err != nil do fail("no folder to write in: %s", os.error_string(err))
	options.temp = temp
	for signal in ENDING do libc.signal(signal, on_signal)
	status := run()
	_ = os.remove_all(options.temp)
	os.exit(status)
}

// The seed of the next module, for whichever worker asks.
next_seed :: proc() -> u64 {
	return sync.atomic_add(&counts.next, 1)
}
