package opt

// What was kept whole while the functions were worked on, as more is known of it like that, becomes what a machine does. It's the last pass.
lower :: proc(program: ^Program) -> Problem {
	Lowering :: struct {
		quick: Quick_Ways,
		own:   []^Function, // those that aren't done yet
	}
	first: ^Function
	for f in program.functions do if f != nil {
		first = f
		break
	}
	if first == nil do return nil
	own := make([]^Function, len(program.functions)) // `point_quick` adds others
	copy(own, program.functions[:])
	bodies := make([dynamic]Body, len(own))
	l := Lowering{{program = program, bodies = &bodies, arena = first.arena}, own}
	for f in own do if f != nil do point_quick(&l.quick, f) or_return
	for name in COUNTING { // first, as they go into the others
		i := find_function(program, name)
		if i == NO_FUNCTION do continue
		finish(&l.quick, own[i]) or_return
		bodies[i] = body_of(own[i], false)
		bodies[i].any_loop = name == COUNTING[0]
		own[i] = nil
	}
	each(len(own), threads_of(program), &l, proc(l: ^Lowering, i, thread: int) -> Problem {
		if l.own[i] == nil do return nil
		take_function(l.quick.program, l.own[i], thread)
		return finish(&l.quick, l.own[i])
	}) or_return
	return remove_unused(program)
}

// A quick way that's put where it's needed takes a call and a return less, and is 20 to 100 bytes longer than calling. There are more counts than any other call,
// so they're most of what a program would grow by. It's worth that in a loop and in a function that's small enough to be what one calls, but not in a large loop:
// what that does takes long enough without. The numbers are where it stops paying: beyond them a program with everything in it grows by several times what the
// loops of the lab gain. Only a retain is worth it in any loop, as it's the shortest and hardly ever has to call anything.
@(private = "file")
SMALL_FUNCTION :: 75
@(private = "file")
IN_SMALL :: Rules {
	anywhere = 0,
	usual    = 42, // which all of them are within, but those that clear a lot
	in_loop  = 90,
	loop     = 200,
	only     = 500,
	grown    = 20000, // it's the last to make one larger, and `write` can't do more than 32768
}
@(private = "file")
IN_LARGE :: Rules{anywhere = 0, usual = 0, in_loop = 90, loop = 200, only = 500, grown = 20000}

@(private = "file")
finish :: proc(quick: ^Quick_Ways, f: ^Function) -> Problem {
	grew := inline_into(f, quick.bodies[:], machine_size(f) <= SMALL_FUNCTION ? IN_SMALL : IN_LARGE) != 0
	settle_quick(quick, f)
	return read_unwound(f) || grew ? tidy(f) : nil
}

// Whether something is being unwound is the byte at sl_unwinding, which is this thread's own, and 0 if nothing is. That's all there is to `lab_unwound`, which a
// GUARD is a call of. So one is a read and a branch here, and not a call.
@(private = "file")
read_unwound :: proc(f: ^Function) -> (any: bool) {
	for b in f.order.items {
		code := &get_block(f, b).code
		at := max(len(code.items) - 2, 0)
		asks := code.items[at]
		if get(f, asks).op != .Unwound do continue
		flag := floating(f, {op = .Symbol, kind = .Address, flags = {.Thread}}, "sl_unwinding")
		byte := make_inst(f, {op = .Load, kind = .Word, width = 1, a = flag, block = b})
		none := constant(f, 0)
		get(f, asks)^ = {op = .Ne, kind = .Bool, a = byte, b = none, block = b}
		end := last(code^)^
		last(code^)^ = asks
		code.items[at] = byte
		push(f.arena, code, end)
		any = true
	}
	return any
}
