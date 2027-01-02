package x86_64

import "core:fmt"
import "core:mem"
import "core:slice"
import "../../opt"
import "../codegen"

// Functions and the loops with no other in them start at a multiple of this.
// How fast a loop runs depends on where it is in such lines, so without it
// an edit elsewhere made one up to 8% slower. It makes a program 3% larger.
LINE :: 32

// Select from the program after lower, while its values and the arguments
// of each edge are still there. Joining the working threads here keeps all
// those views within the lifetime of the program.
write_function :: proc(w: ^Writer) -> opt.Problem {
	select_steps(w)
	if problem := homes(w); problem != nil do return problem
	layout(w)
	if w.problem != nil do return w.problem
	w.framed = w.frame != 0 || w.saved != 0 || places(&w.f.sig).words != 0 || (w.calls && !tail_calls_only(w))
	append(&w.o.written, Written{len(w.o.rets), w.saved, w.framed})
	if w.framed do enter(w.o, w.frame, w.saved)
	parameters(w)
	codegen.fit(&w.labels, len(w.blocks))
	clear(&w.jumps)
	fallthroughs(w)
	codegen.fit(&w.around, len(w.blocks))
	mem.zero_slice(w.around[:])
	for b in w.f.order.items do if w.blocks[b].head && w.shape.outer[b] != NOWHERE do w.around[w.shape.outer[b]] = true
	scalar := 0
	for j := 0; j < len(w.order); j += 1 {
		b := w.order[j]
		next := j+1 < len(w.order) ? w.order[j+1] : NOWHERE
		if scalar != 0 {
			// The loop's ordinary label is already on the groups of eight.
			w.labels[scalar], scalar = len(w.o.text), 0
		} else {
			if starts_loop(w, j) do align(w, LINE)
			if next != NOWHERE && w.blocks[next].head do scalar = byte_sums(w, next, b)
			w.labels[b] = len(w.o.text)
		}
		if w.opts.check && b != 0 do entering(w, b)
		for &step in w.steps[w.code[b].begin:w.code[b].end] {
			if w.opts.check {
				inputs(w, &step, true)
				if w.problem != nil do return w.problem
				if step.lost != CALLER_SAVED do forget(w, step.lost)
			}
			i := &w.insts[step.id]
			if i.op == .Branch && w.insts[i.a].op == .Eq && membership(w, &j) do break
			emit(w, &step, next)
			if w.problem != nil do return w.problem
			if !w.framed && i.op == .Call do break
		}
	}
	if w.problem != nil do return w.problem
	return finish(w.o, w.start, w.jumps[:], w.labels[:])
}

Named :: struct {hash: u64, f: ^opt.Function}
Part :: struct {
	functions: [dynamic]Named,
	weight: int,
	path: cstring,
}

write_part :: proc(part: ^Part, opts: Options) -> opt.Problem {
	slice.sort_by(part.functions[:], proc(a, b: Named) -> bool {
		return a.hash != b.hash ? a.hash < b.hash : string(a.f.sig.name) < string(b.f.sig.name)
	})
	o: Object
	begin_object(&o, len(part.functions))
	for named, i in part.functions {
		if int(symbol(&o, string(named.f.sig.name))) != o.first+i do return "duplicate function symbol"
	}
	scratch: Scratch
	temporary: opt.Arena
	defer opt.arena_clear(&temporary)
	for named, i in part.functions {
		f := named.f
		for len(o.text) % LINE != 0 do append(&o.text, 0xcc)
		w := Writer{scratch = &scratch, f = f, insts = f.insts.items, blocks = f.blocks.items, o = &o,
		            opts = opts, registers = opts.registers, start = len(o.text)}
		{
			context.allocator = opt.arena_allocator(&temporary)
			w.shape = opt.shape(f)
		}
		if why, wrong := write_function(&w).?; wrong do return fmt.aprintf("%s: %s", f.sig.name, why)
		opt.arena_empty(&temporary)
		define_function(&o, i, w.start, len(o.text)-w.start)
	}
	return write_object(&o, part.path)
}

// A function's part and its order within that part depend on its name
// alone. Start heavier parts first. Even an empty part gets an ELF file.
write_parts :: proc(functions: []^opt.Function, paths: []cstring, threads: int, opts: Options) -> opt.Problem {
	Work :: struct {parts: []Part, opts: Options}
	work := Work{make([]Part, len(paths)), opts}
	for &part, i in work.parts do part.path = paths[i]
	for f in functions {
		if f == nil do continue
		hash := u64(1469598103934665603)
		for c in transmute([]u8)string(f.sig.name) do hash = (hash ~ u64(c))*1099511628211
		part := &work.parts[hash % u64(len(paths))]
		append(&part.functions, Named{hash, f})
		part.weight += len(f.insts.items)
	}
	slice.stable_sort_by(work.parts, proc(a, b: Part) -> bool { return a.weight > b.weight })
	return opt.each(len(paths), threads, &work, proc(work: ^Work, i, thread: int) -> opt.Problem {
		return write_part(&work.parts[i], work.opts)
	})
}
