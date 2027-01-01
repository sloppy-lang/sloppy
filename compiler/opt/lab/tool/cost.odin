package main

import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sys/linux"
import opt "../../"

// What the optimizer takes for a module, step by step: reading, each pass with the tidying after it, and writing.

@(private = "file")
Step :: struct {
	name:         string,
	nanoseconds:  u64, // of this process's CPU time, with what the kernel did for it
	instructions: u64, // that it ran itself. 0 if this machine doesn't say
}

time :: proc(args: []string) {
	how := opt.Optimize{threads = 1}
	seconds := 20.0
	modules: [dynamic]string
	for i := 0; i < len(args); i += 1 {
		switch args[i] {
		case "--opt": how.passes = passes_after(args, &i)
		case "--runtime": how.runtime = true
		case "--seconds":
			text := after(args, &i)
			fine: bool
			seconds, fine = strconv.parse_f64(text)
			if !fine || !(seconds >= 0) do fail("--seconds %s: that can't be", text)
		case: append(&modules, args[i])
		}
	}
	if len(modules) == 0 do fail("time [--opt PASS,...] [--runtime] [--seconds N] MODULE...")
	for path, m in modules {
		file: opt.Module_File
		read_module(path, &file)
		defer opt.arena_clear(&file.arena)
		without_lines(&file.module)
		how.arm64 = strings.has_prefix(file.called.target, "aarch64")
		best, rounds, first := fastest(&file.module, how, seconds)
		code := 0
		for f in file.module.functions do code += len(f.code)
		all := in_all(best)
		fmt.printfln("%s%s: %d functions, %d instructions", m > 0 ? "\n" : "", path, len(file.module.functions), code)
		fmt.printfln("  %-18s %9s %9s %10s %20s", "", "ms", "share", "ns each", "instructions each")
		row :: proc(step, all: Step, code: int) {
			each := f64(max(code, 1))
			fmt.printfln("  %-18s % 9.2f % 8.1f%% % 10.1f % 20.1f", step.name, f64(step.nanoseconds) / 1e6, 100 * f64(step.nanoseconds) / f64(max(all.nanoseconds, 1)),
				f64(step.nanoseconds) / each, f64(step.instructions) / each)
		}
		for step in best do row(step, all, code)
		row(all, all, code)
		fmt.printfln("  `each` is each of the module's instructions. It's the fastest of %d rounds: the first, which is all that a build does, took %.2f ms.", rounds, f64(first) / 1e6)
	}
}

// Goes over a module again and again, on one thread, until it doesn't get faster or these seconds are over. What it gives is of the fastest round, as others use
// the machine too, and that can only make one slower. `first` is the nanoseconds of the first round, which is the only one there is in a build.
@(private = "file")
fastest :: proc(module: ^opt.Lab_Module, how: opt.Optimize, seconds: f64) -> (best: []Step, rounds: int, first: u64) {
	Watch :: struct {
		meter:  Meter,
		before: Step, // when the step that's going on began
		steps:  [dynamic]Step,
	}
	ENOUGH :: 5 // rounds that weren't faster by more than half a percent
	watch := Watch{meter = meter_open(), steps = make([dynamic]Step)}
	how := how
	how.done_data = &watch
	how.done = proc(data: rawptr, step: string) {
		w := (^Watch)(data)
		now := meter_now(w.meter)
		append(&w.steps, Step{step, now.nanoseconds - w.before.nanoseconds, now.instructions - w.before.instructions})
		w.before = meter_now(w.meter)
	}
	end := meter_now(watch.meter).nanoseconds + u64(seconds * 1e9)
	for since := 0; since < ENOUGH && (rounds == 0 || meter_now(watch.meter).nanoseconds < end); rounds += 1 {
		clear(&watch.steps)
		made: opt.Optimized
		watch.before = meter_now(watch.meter)
		if why, wrong := opt.optimize(module, how, &made).?; wrong do fail("%s", why)
		opt.optimized_clear(&made)
		took, least := in_all(watch.steps[:]).nanoseconds, in_all(best).nanoseconds
		if rounds == 0 do first = took
		since = rounds == 0 || f64(took) < 0.995 * f64(least) ? 0 : since + 1
		if rounds > 0 && took >= least do continue
		delete(best)
		best = slice.clone(watch.steps[:])
	}
	return
}

@(private = "file")
in_all :: proc(steps: []Step) -> Step {
	sum := Step{name = "in all"}
	for step in steps {
		sum.nanoseconds += step.nanoseconds
		sum.instructions += step.instructions
	}
	return sum
}

@(private = "file")
Meter :: struct {
	counter: linux.Fd,
	counts:  bool, // whether the machine lets us count instructions
}

@(private = "file")
meter_open :: proc() -> (meter: Meter) {
	// Of this process and all its threads from here on, as the optimizer has its own, and without the kernel, as that's all that anybody may ask for.
	what := linux.Perf_Event_Attr{type = .HARDWARE, size = size_of(linux.Perf_Event_Attr), flags = {.Exclude_Kernel, .Exclude_HV, .Inherit}}
	what.config.hw = .INSTRUCTIONS
	wrong: linux.Errno
	meter.counter, wrong = linux.perf_event_open(&what, 0, -1, -1)
	meter.counts = wrong == nil
	return
}

@(private = "file")
meter_now :: proc(meter: Meter) -> (spent: Step) {
	at, _ := linux.clock_gettime(.PROCESS_CPUTIME_ID)
	spent.nanoseconds = u64(at.time_sec) * 1e9 + u64(at.time_nsec)
	if meter.counts do _, _ = linux.read(meter.counter, mem.ptr_to_bytes(&spent.instructions))
	return
}
