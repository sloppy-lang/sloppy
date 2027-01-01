package opt

import "core:fmt"
import "core:strings"

// Takes a module through passes, for whoever is to write what comes of it as machine code.
//
// Each function goes from its reading to its writing on its own, so what's made of it doesn't depend on the threads. A pass that's given the whole program
// needs all of them at once: then they're all read first, and written last.

// What to do to a module, and what's known of what it's linked with.
Optimize :: struct {
	passes:      []^Pass, // none of them: each function is read and written back
	checked:     bool, // `check` goes over it after each pass, and what's written is read once more
	arm64:       bool,
	runtime:     bool, // it's linked with the kit's release runtime, for a machine with addresses of 8 bytes
	threads:     int, // at most so many. What's made doesn't depend on it
	// Whether something the module is linked with refers to a function, by its name. One that nothing does can go once no function in the module comes to it.
	// Where this is nil that isn't known, and all of them stay.
	needed:      proc(data: rawptr, name: cstring) -> bool,
	needed_data: rawptr,
	data:        Data_At, // what's at a symbol that never changes. Where it asks nobody, nothing is known of any
	// Called after each step, with what that was, for whoever times them. Then all the functions go through one step before the next, whatever the passes are.
	// `context.allocator` is memory that goes once they're all done.
	done:        proc(data: rawptr, step: string),
	done_data:   rawptr,
}

// What came of it, which points to things of the given module too. It's there until `optimized_clear`.
Optimized :: struct {
	module: Lab_Module,
	// One for each thread, with what the functions were made of. What `write` makes points to names and signatures there, as passes make some of those.
	arenas: []Arena,
}

// The passes by these names, which have a comma between them, in `context.allocator`. `read` can come first, and is nothing more than what's done anyway.
passes_named :: proc(names: string) -> (passes: []^Pass, problem: Problem) {
	found := make([dynamic]^Pass)
	left := names
	for first := true; left != ""; first = false {
		name: string
		name, _, left = strings.partition(left, ",")
		if first && name == "read" do continue
		pass := find_pass(name)
		if pass == nil do return nil, fmt.aprintf("there's no pass `%s`", name)
		append(&found, pass)
	}
	return found[:], nil
}

// What the passes make of a module, which has nothing for a debugger: what there is of that says which instruction is meant, and they're others after this.
// The text of a problem is in `context.allocator`, and then there's nothing in `made`.
optimize :: proc(module: ^Lab_Module, how: Optimize, made: ^Optimized) -> Problem {
	return run_passes(module, how, made, nil, nil)
}

// A writer that takes SSA can use the program as it stands, without
// converting its block arguments to slots and packing another Lab_Module.
// All workers using it must have finished when `emit` returns.
optimize_for :: proc(module: ^Lab_Module, how: Optimize, data: ^$T, emit: proc(data: ^T, program: ^Program) -> Problem) -> Problem {
	made: Optimized
	defer optimized_clear(&made)
	return run_passes(module, how, &made, data, transmute(Emit_Program)emit)
}

@(private = "file")
Emit_Program :: proc(data: rawptr, program: ^Program) -> Problem

@(private = "file")
run_passes :: proc(module: ^Lab_Module, how: Optimize, made: ^Optimized, data: rawptr, emit: Emit_Program) -> Problem {
	made^ = {}
	code := 0
	for &f in module.functions {
		if f.file != nil || f.lines != nil || f.names != nil do return fmt.aprintf("%s: it has lines or names for a debugger", f.sig.name)
		code += len(f.code)
	}
	made.module = module^
	made.arenas = make([]Arena, clamp(code / 10000, 1, max(how.threads, 1)), heap())
	memory: Arena // for what's forgotten once all of it is done
	defer arena_clear(&memory)
	r := Run{module = module, how = how, arenas = made.arenas}
	problem: Problem
	{
		context.allocator = arena_allocator(&memory)
		context.temp_allocator = context.allocator
		whole := emit != nil || how.done != nil
		for pass in how.passes do whole ||= pass.program != nil
		problem = whole ? together(&r, data, emit) : apart(&r)
	}
	if why, wrong := problem.?; wrong {
		defer optimized_clear(made) // the writer's message can be in a function arena
		return clone_text(why, context.allocator)
	}
	made.module.functions = r.made
	return nil
}

// Gives all of it back. What's empty already can be given too.
optimized_clear :: proc(made: ^Optimized) {
	for &arena in made.arenas do arena_clear(&arena)
	delete(made.arenas, heap())
	made^ = {}
}

@(private = "file")
Run :: struct {
	module:  ^Lab_Module, // as it was given
	how:     Optimize,
	arenas:  []Arena,
	made:    []Lab_Fn, // in the first of them
	program: Program, // where a pass is given all of them
	pass:    ^Pass, // that goes over that now
}

@(private = "file")
apart :: proc(r: ^Run) -> Problem {
	r.made = arena_make(&r.arenas[0], Lab_Fn, len(r.module.functions))
	return each(len(r.module.functions), len(r.arenas), r, proc(r: ^Run, i, thread: int) -> Problem {
		f := read_one(r, i, thread) or_return
		for pass in r.how.passes do run_on(r, f, pass, thread) or_return
		return write_one(r, i, f, thread)
	})
}

@(private = "file")
together :: proc(r: ^Run, data: rawptr, emit: Emit_Program) -> Problem {
	given, threads, program := len(r.module.functions), len(r.arenas), &r.program
	// Its lists are in the memory of the whole run, as a pass adds to them.
	program^ = {from = r.module, arm64 = r.how.arm64, runtime = r.how.runtime, arenas = r.arenas}
	program.functions = make([dynamic]^Function, given)
	program.by_name = make(map[string]u32, given)
	for &f, i in r.module.functions do if string(f.sig.name) not_in program.by_name do program.by_name[string(f.sig.name)] = u32(i)
	each(given, threads, r, proc(r: ^Run, i, thread: int) -> Problem {
		f := read_one(r, i, thread) or_return
		f.kept = r.how.needed == nil || r.how.needed(r.how.needed_data, f.sig.name)
		r.program.functions[i] = f
		return nil
	}) or_return
	done(r, "read")
	find_calls(program) or_return
	done(r, "find the calls")
	for pass in r.how.passes {
		r.pass = pass
		if pass.program != nil { // with scratch memory of its own
			each(1, 1, r, proc(r: ^Run, i, thread: int) -> Problem {
				return told(r.pass.program(&r.program), r.pass.name, "")
			}) or_return
		} else {
			each(len(program.functions), threads, r, proc(r: ^Run, i, thread: int) -> Problem {
				f := r.program.functions[i]
				return f != nil ? run_on(r, f, r.pass, thread) : nil
			}) or_return
		}
		done(r, pass.name)
		if r.how.checked {
			each(1, 1, r, proc(r: ^Run, i, thread: int) -> Problem {
				return told(check(&r.program), r.pass.name, "")
			}) or_return
		}
	}
	if emit != nil do return emit(data, program)
	all := len(program.functions) // with those that passes added, after the module's own
	r.made = arena_make(&r.arenas[0], Lab_Fn, all)
	each(all, threads, r, proc(r: ^Run, i, thread: int) -> Problem {
		f := r.program.functions[i]
		return f != nil ? write_one(r, i, f, thread) : nil
	}) or_return
	// One that's too long is written as it was given, and then calls what it called then. So what was removed is needed after all.
	as_given := false
	for &f, i in r.module.functions do as_given ||= program.functions[i] != nil && raw_data(r.made[i].code) == raw_data(f.code)
	left := 0
	for f, i in program.functions {
		if f == nil && !(as_given && i < given) do continue
		r.made[left] = f != nil ? r.made[i] : r.module.functions[i]
		left += 1
	}
	r.made = r.made[:left]
	done(r, "write")
	return nil
}

@(private = "file")
done :: proc(r: ^Run, step: string) {
	if r.how.done != nil do r.how.done(r.how.done_data, step)
}

@(private = "file")
read_one :: proc(r: ^Run, i, thread: int) -> (f: ^Function, problem: Problem) {
	from := &r.module.functions[i]
	f, problem = read(from, &r.arenas[thread])
	if problem == nil {
		if r.how.data.ask != nil do f.data = &r.how.data
		if r.how.checked do problem = check(f)
	}
	return f, told(problem, "read", string(from.sig.name))
}

@(private = "file")
run_on :: proc(r: ^Run, f: ^Function, pass: ^Pass, thread: int) -> Problem {
	f.arena = &r.arenas[thread] // which another thread may have read it into
	problem := pass.function(f)
	if problem == nil && r.how.checked do problem = check(f)
	return told(problem, pass.name, string(f.sig.name))
}

@(private = "file")
write_one :: proc(r: ^Run, i: int, f: ^Function, thread: int) -> Problem {
	read_again :: proc(is: ^Lab_Fn) -> Problem {
		arena: Arena
		defer arena_clear(&arena)
		f := read(is, &arena) or_return
		return check(f)
	}
	is, problem := write(f, &r.arenas[thread])
	if problem == nil {
		if is.code != nil {
			r.made[i] = is
			if r.how.checked do problem = read_again(&is)
		} else if i < len(r.module.functions) { // it's too long
			r.made[i] = r.module.functions[i]
		} else {
			problem = "it's too long, and there's no other to write"
		}
	}
	return told(problem, "write", string(f.sig.name))
}

// What went wrong, with what was being done and which function that was with, where it doesn't say so itself.
@(private = "file")
told :: proc(problem: Problem, what, function: string) -> Problem {
	why, wrong := problem.?
	if !wrong do return nil
	if !strings.contains(why, function) do why = fmt.aprintf("%s: %s", function, why)
	if !strings.has_prefix(why, what) do why = fmt.aprintf("%s: %s", what, why)
	return why
}
