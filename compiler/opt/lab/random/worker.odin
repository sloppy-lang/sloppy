#+build linux
package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"
import lab "../"
import opt "../../"

// What each function is to do with each input.
Expected :: struct {
	first:         u64,
	of:            []lab.Outcome,
	skip:          []u8, // 1 for what isn't run, as `lab.Ask` has it
	runs, skipped: u64, // of the functions that say what they're called with, as the compiler's helpers don't
}

Fault :: enum {None, Refused, Died, Slow, Unloadable, Differs}

Found :: struct {
	fault:           Fault,
	function, input: int,
	ran:             lab.Ran,
	why:             string,
	looked:          u64, // how many runs were looked at
}

// One of the processes that go over modules.
Worker :: struct {
	number: int,
	temp:   string,
	runner: Runner,
	said:   ^Said,
	ran:    []lab.Ran, // how runs went in a process of their own
}

// What a process of its own says, in memory that whoever asked has too.
Said :: struct {
	writing: bool, // the optimizer is done, and it's the writer's turn
	size:    int,
	why:     [4096]u8, // what's wrong
}

new_worker :: proc(number: int) -> ^Worker {
	w := new(Worker)
	w.number, w.temp, w.said = number, fmt.aprintf("%s/%d", options.temp, number), &shared(Said, 1)[0]
	if err := os.make_directory(w.temp); err != nil do fail("%s: %s", w.temp, os.error_string(err))
	return w
}

is_needed :: proc(function: cstring) -> bool {
	return options.needed || lab.needed(string(function))
}

// Goes over the next modules until it's been long enough, or enough has failed.
work :: proc(w: ^Worker) {
	memory: opt.Arena
	context.allocator = opt.arena_allocator(&memory)
	context.temp_allocator = context.allocator
	for {
		timed := options.to == max(u64)
		if timed && time.duration_seconds(time.tick_since(began)) >= options.seconds || sync.atomic_load(&counts.failures) >= options.most do return
		seed := next_seed()
		if seed >= options.to do return
		counts.at[w.number] = seed
		for which in 0 ..< 4 {
			how := options.how
			how.cas, how.beyond = which & 1 == 0, which & 2 == 0
			ways := make([dynamic]int)
			for way, i in options.ways do if takes_cas(way) == how.cas && goes_beyond(way) == how.beyond do append(&ways, i)
			if len(ways) == 0 do continue
			module := lab.make_module(seed, how, &memory)
			try(w, seed, fmt.aprint(seed), &module, {today = how.today, written = lab.left_by_a_pass(seed, how)}, ways[:])
		}
		opt.arena_clear(&memory)
	}
}

// One module, in these ways.
try :: proc(w: ^Worker, seed: u64, name: string, module: ^opt.Lab_Module, rules: opt.Valid_Rules, ways: []int) {
	if why, wrong := opt.invalid(module, rules).?; wrong {
		say("%s isn't a valid module, which is a mistake in make.odin: %s", name, why)
		sync.atomic_add(&counts.failures, 1)
		return
	}
	to := expected(module, seed * 1000)
	sync.atomic_add(&counts.modules, 1)
	sync.atomic_add(&counts.functions, u64(len(module.functions)))
	for f in module.functions do sync.atomic_add(&counts.instructions, u64(len(f.code)))
	sync.atomic_add(&counts.runs, to.runs)
	sync.atomic_add(&counts.left_out, to.skipped)
	for i in ways {
		way := &options.ways[i]
		found := held(w, way, module, &to)
		sync.atomic_add(&counts.ran[i], found.looked)
		if found.fault == .None do continue
		if sync.atomic_add(&counts.failures, 1) >= options.most do return
		report(w, way, name, module, rules, &to, &found)
	}
}

expected :: proc(module: ^opt.Lab_Module, first: u64) -> (all: Expected) {
	inputs := options.inputs
	all = {first = first, of = make([]lab.Outcome, len(module.functions) * inputs), skip = make([]u8, len(module.functions) * inputs)}
	by := lab.interpreter(module)
	for f, i in module.functions {
		of, skip := all.of[i * inputs:][:inputs], all.skip[i * inputs:][:inputs]
		if _, is := lab.read_name(string(f.sig.name)); !is {
			slice.fill(skip, 1)
			continue
		}
		all.runs += u64(inputs)
		for &one, input in of {
			one = lab.interpret(by, i, first + u64(input), 1)
			fair := one.end != .Undefined && one.end != .Long
			if fair {
				other := lab.interpret(by, i, first + u64(input), 2)
				fair = other.end == one.end && other.seen == one.seen
			}
			if fair do continue
			skip[input] = 1
			all.skipped += 1
		}
	}
	return
}

// What's made of a module does that it shouldn't, in the smallest function there's anything in.
held :: proc(w: ^Worker, way: ^Way, module: ^opt.Lab_Module, to: ^Expected) -> (found: Found) {
	ran: []lab.Ran
	if way.by_passes do found, ran = run_optimized(w, way, module, to)
	else do found, ran = run_written(w, way, module, to)
	if found.fault != .None do return
	for is, i in ran {
		if to.skip[i] != 0 || is.end == .None do continue
		found.looked += 1
		if is.end == to.of[i].end && is.seen == to.of[i].seen do continue
		function := i / options.inputs
		if found.fault != .None && len(module.functions[found.function].code) <= len(module.functions[function].code) do continue
		found.fault, found.function, found.input, found.ran = .Differs, function, i % options.inputs, is
	}
	return
}

// Does something in a process of its own, so if that crashes, or doesn't end, it's only a failure. So is what it says is wrong.
@(private = "file")
apart :: proc(w: ^Worker, data: ^$T, work: proc(w: ^Worker, data: ^T) -> opt.Problem) -> Found {
	@(static) said: ^Said // for a panic there, which says more than the signal it ends with
	said = w.said
	said^ = {}
	pid, is_child := fork()
	if is_child {
		context.assertion_failure_proc = proc(prefix, message: string, loc: runtime.Source_Code_Location) -> ! {
			context.allocator = runtime.heap_allocator()
			said.size = copy(said.why[:], fmt.aprintf("%s(%d) %s: %s", loc.file_path, loc.line, prefix, message))
			posix._exit(1)
		}
		limit := posix.rlimit{20, 20}
		posix.setrlimit(.CPU, &limit)
		why, wrong := work(w, data).?
		if wrong do said.size = copy(said.why[:], why)
		posix._exit(wrong ? 1 : 0)
	}
	status := wait_for(pid)
	if posix.WIFEXITED(status) && posix.WEXITSTATUS(status) == 0 do return {}
	who := said.writing ? "the writer" : "the optimizer"
	if !posix.WIFSIGNALED(status) do return {fault = .Refused, why = fmt.aprintf("%s refused it: %s", who, string(said.why[:said.size]))}
	signal := posix.WTERMSIG(status)
	if signal == .SIGKILL || signal == .SIGXCPU do return {fault = .Slow, why = fmt.aprintf("%s took more than 20 seconds", who)}
	return {fault = .Died, why = fmt.aprintf("%s was ended by a signal: %s", who, posix.strsignal(signal))}
}

// What the optimizer makes of a module for one of the ways. Where that's told what's beside the module, it's as in a release build.
@(private = "file")
optimize :: proc(way: ^Way, module: ^opt.Lab_Module, made: ^opt.Optimized) -> opt.Problem {
	how := opt.Optimize{passes = options.passes, checked = true, arm64 = options.how.arm64, runtime = way.by_passes, threads = 1}
	if way.by_passes || way.told {
		how.needed = proc(data: rawptr, name: cstring) -> bool {return is_needed(name)}
		how.data = lab.constants_data(new_clone(lab.constants_of(module)))
	}
	return opt.optimize(module, how, made)
}

// Where a writer writes, and after that the data beside the module, which goes with every writer's.
@(private = "file")
objects_of :: proc(w: ^Worker, way: ^Way) -> []string {
	parts := lab.writes_parts(way.entry) ? PARTS : 1
	paths := make([]string, parts + 1)
	for part in 0 ..< parts do paths[part] = fmt.aprintf("%s/%s-%d.o", w.temp, way.name, part)
	paths[parts] = fmt.aprintf("%s/data.o", w.temp)
	return paths
}

@(private = "file")
names_of :: proc(module: ^opt.Lab_Module) -> []string {
	names := make([]string, len(module.functions))
	for f, i in module.functions do names[i] = string(f.sig.name)
	return names
}

// Has a writer write the module, and runs that. Of one that's told what's beside it, only the functions are run that this refers to: the others are its own to
// change, or to leave out.
@(private = "file")
run_written :: proc(w: ^Worker, way: ^Way, module: ^opt.Lab_Module, to: ^Expected) -> (found: Found, ran: []lab.Ran) {
	Writing :: struct {
		way:     ^Way,
		module:  ^opt.Lab_Module,
		objects: []string,
	}
	kept, skip := make([dynamic]cstring), slice.clone(to.skip)
	if way.told do for f, i in module.functions {
		if is_needed(f.sig.name) do append(&kept, f.sig.name)
		else do slice.fill(skip[i * options.inputs:][:options.inputs], 1)
	}
	objects := objects_of(w, way)
	constants := lab.constants_of(module)
	if err := os.write_entire_file(slice.last(objects), lab.constants_object(&constants, kept[:], options.how.arm64)); err != nil do fail("%s: %s", slice.last(objects), os.error_string(err))
	writing := Writing{way, module, objects}
	found = apart(w, &writing, proc(w: ^Worker, is: ^Writing) -> opt.Problem {
		given, made := is.module^, opt.Optimized{}
		release := lab.Release{others = raw_data([]cstring{strings.clone_to_cstring(slice.last(is.objects))}), other_count = 1}
		if options.optimized {
			narrow := opt.narrow_functions(given.functions)
			optimize(is.way, is.module, &made) or_return
			given = made.module
			release.optimized, release.narrow, release.narrow_count = true, raw_data(narrow), uintptr(len(narrow))
		}
		w.said.writing = true
		return lab.write_module(is.way.writer, is.way.entry, &given, is.objects[:len(is.objects) - 1], release)
	})
	if found.fault != .None do return
	ran, _, found.why = ask_runner(&w.runner, objects, names_of(module), to.first, options.inputs, skip)
	if found.why != "" do found.fault = .Unloadable
	return
}

// Runs a function of what the passes made. It can take more steps, as `write` has some operations made of a few.
@(private = "file")
interpret_optimized :: proc(by: ^lab.Interpreter, function: int, input: u64, said: ^strings.Builder = nil) -> lab.Outcome {
	by.most_steps = 1 << 19
	return lab.interpret(by, function, input, 3, said)
}

// Has the passes go over it, and the interpreter run what they made. A function that they left out isn't run.
@(private = "file")
run_optimized :: proc(w: ^Worker, way: ^Way, module: ^opt.Lab_Module, to: ^Expected) -> (found: Found, ran: []lab.Ran) {
	Running :: struct {
		way:    ^Way,
		module: ^opt.Lab_Module,
		to:     ^Expected,
	}
	count := len(to.skip)
	if count > len(w.ran) {
		if w.ran != nil do free_shared(w.ran)
		w.ran = shared(lab.Ran, count)
	}
	slice.zero(w.ran)
	running := Running{way, module, to}
	found = apart(w, &running, proc(w: ^Worker, is: ^Running) -> opt.Problem {
		made: opt.Optimized
		optimize(is.way, is.module, &made) or_return
		if why, wrong := opt.invalid(&made.module, opt.Valid_Rules{written = true}).?; wrong do return fmt.aprintf("what it wrote is wrong: %s", why)
		at := make(map[string]int)
		for f, i in made.module.functions do at[string(f.sig.name)] = i
		for f in is.module.functions {
			if is_needed(f.sig.name) && string(f.sig.name) not_in at do return fmt.aprintf("%s is gone, and something outside needs it", f.sig.name)
		}
		by := lab.interpreter(&made.module)
		for skip, i in is.to.skip {
			function, there := at[string(is.module.functions[i / options.inputs].sig.name)]
			if skip != 0 || !there do continue
			outcome := interpret_optimized(by, function, is.to.first + u64(i % options.inputs))
			w.ran[i] = {seen = outcome.seen, end = outcome.end}
		}
		return nil
	})
	return found, w.ran[:count]
}

// Everything one run of a function did, for a person.
@(private = "file")
told :: proc(w: ^Worker, way: ^Way, module: ^opt.Lab_Module, function: int, input: u64) -> string {
	name := string(module.functions[function].sig.name)
	if way.by_passes {
		made: opt.Optimized
		if why, wrong := optimize(way, module, &made).?; wrong do return why
		said := strings.builder_make()
		for f, i in made.module.functions do if string(f.sig.name) == name {
			outcome := interpret_optimized(lab.interpreter(&made.module), i, input, &said)
			return fmt.aprintf("%s  %s%s%s\n", strings.to_string(said), lab.END_NAMES[outcome.end], outcome.why == "" ? "" : ": ", outcome.why)
		}
		return fmt.aprintf("  %s is gone\n", name)
	}
	ran, said, why := ask_runner(&w.runner, objects_of(w, way), {name}, input, 1, {0}, talk = true)
	return why != "" ? fmt.aprintf("  %s\n", why) : fmt.aprintf("%s  %s\n", said, lab.END_NAMES[ran[0].end])
}

// Saves a module that fails, makes it smaller for as long as it does, and writes down what it does and what it should have done.
@(private = "file")
report :: proc(w: ^Worker, way: ^Way, name: string, module: ^opt.Lab_Module, rules: opt.Valid_Rules, to: ^Expected, found: ^Found) {
	after, modules := time.duration_seconds(time.tick_since(began)), sync.atomic_load(&counts.modules)
	base := fmt.aprintf("%s/%s-%s", options.out, name, way.name)
	called := opt.Called{target = options.target}
	problem := opt.save_module(module, called, fmt.aprintf("%s.lab", base))
	small := module^
	memory: opt.Arena
	defer opt.arena_clear(&memory)
	if !options.as_is && found.fault != .Slow {
		Trying :: struct {
			w:     ^Worker,
			way:   ^Way,
			rules: opt.Valid_Rules,
			first: u64,
			fault: Fault,
		}
		trying := Trying{w, way, rules, to.first, found.fault}
		fails := lab.Still_Fails {
			data = &trying,
			ask = proc(data: rawptr, tried: ^opt.Lab_Module) -> bool {
				context.temp_allocator = context.allocator
				is := (^Trying)(data)
				if opt.invalid(tried, is.rules) != nil do return false
				to := expected(tried, is.first)
				return held(is.w, is.way, tried, &to).fault == is.fault
			},
		}
		small = lab.smaller(module, fails, time.Duration(options.smaller * f64(time.Second)), &memory)
		if problem == nil do problem = opt.save_module(&small, called, fmt.aprintf("%s-small.lab", base))
	}
	if why, wrong := problem.?; wrong do say("%s", why)

	again := expected(&small, to.first)
	is := held(w, way, &small, &again)
	b := strings.builder_make()
	fmt.sbprintf(&b, "Module %s", name)
	if options.optimized do fmt.sbprintf(&b, ", as opt makes it with %s", options.said_passes)
	if !way.by_passes do fmt.sbprintf(&b, ", as %s writes it (%s, %s)", way.name, way.path, way.entry)
	if options.target != "" do fmt.sbprintf(&b, " for %s", options.target)
	fmt.sbprint(&b, "\n\n")
	instructions := 0
	for &f in small.functions {
		fmt.sbprintln(&b, opt.show(&f))
		instructions += len(f.code)
	}
	if constants := lab.constants_of(&small); len(constants.all) > 0 {
		fmt.sbprintln(&b, "What's in the data that never changes:")
		for &c in constants.all do fmt.sbprintfln(&b, "  %s: %s", c.name, lab.show_constant(&c))
		fmt.sbprintln(&b)
	}
	if options.optimized && is.fault != .Died && is.fault != .Slow {
		made: opt.Optimized
		defer opt.optimized_clear(&made)
		if optimize(way, &small, &made) == nil {
			fmt.sbprint(&b, "What opt makes of that:\n\n")
			for &f in made.module.functions do fmt.sbprintln(&b, opt.show(&f))
		}
	}
	what := is.fault == .None ? "it doesn't fail a second time" : is.why
	if is.fault == .Differs {
		function, input := string(small.functions[is.function].sig.name), to.first + u64(is.input)
		right := again.of[is.function * options.inputs + is.input]
		if is.ran.end == right.end do what = fmt.aprintf("%s %s, but not with what it should do", function, lab.END_NAMES[is.ran.end])
		else do what = fmt.aprintf("%s %s, and should have ended otherwise: %s", function, lab.END_NAMES[is.ran.end], lab.END_NAMES[right.end])
		said := strings.builder_make()
		lab.interpret(lab.interpreter(&small), is.function, input, 1, &said)
		fmt.sbprintf(&b, "Called with input %d, %s should do this:\n%s  %s\nand did this:\n%s", input, function, strings.to_string(said), lab.END_NAMES[right.end],
			told(w, way, &small, is.function, input))
	} else {
		fmt.sbprintln(&b, what)
	}
	fmt.sbprint(&b, "\nWhat each way makes of the module above:\n")
	for &other in options.ways {
		its := held(w, &other, &small, &again)
		fmt.sbprintfln(&b, "  %s: %s", other.name, its.fault == .None ? "right" : its.fault == .Differs ? "wrong" : its.why)
	}
	if err := os.write_entire_file(fmt.aprintf("%s.txt", base), strings.to_string(b)); err != nil do say("%s.txt: %s", base, os.error_string(err))
	line, _, _ := strings.partition(what, "\n")
	say("%s: %s, after %.1f s and %d modules: %s. Now %d instructions in %d functions: %s.txt", way.name, name, after, modules, line[:min(len(line), 200)], instructions,
		len(small.functions), base)
}
