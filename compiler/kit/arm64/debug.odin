package arm64

import "../../opt"
import "../codegen"

// A function of a debug build. x0 takes what an instruction gives, and x1 a
// second operand. All values wait in the frame, but for constants, which are
// made where they're used, and what goes straight to the next instruction.
Debug :: struct {
	using run: ^codegen.Debug_Run,
	frame: ^codegen.Frame,
	f: ^opt.Lab_Fn,
	size: i64, // of the frame, without the saved x29 and x30
	held: u32, // the place that x0 still has a copy of, or X0 for none
	far: bool, // whether a conditional branch needs a plain one to get there
}

debug_ref :: proc(d: ^Debug, name: cstring, kind: u32, weak := false, text: u8 = 0) {
	append(&d.refs, codegen.Debug_Ref{name = name, at = len(d.o.text), kind = kind, weak = weak, thread = kind >= TLSLE_ADD_TPREL_HI12, text = text})
}

// A conditional branch only reaches 1 MiB. Where that isn't enough, skip a
// plain one with the opposite condition.
debug_branch :: proc(d: ^Debug, branch: u32, target: u16) {
	branch := branch
	if d.far && branch != B {
		word(&d.o, branch ~ (branch & B_IF == B_IF ? 1 : 1<<24) | 2<<5)
		branch = B
	}
	append(&d.frame.jumps, codegen.Debug_Jump{len(d.o.text), u32(target)})
	word(&d.o, branch)
}

// Where a word of the stack is. The stack pointer doesn't move, and there's
// room in an instruction for more words above an address than below it.
stack_word :: proc(d: ^Debug, place: u32) -> (base: u32, offset: i64) {
	if place < INCOMING do return SP, i64(place-OUTGOING)*8
	if place < LOCAL do return X29, 16 + i64(place-INCOMING)*8
	return SP, d.size - 8*i64(place-LOCAL+1)
}

in_x0 :: #force_inline proc(d: ^Debug, place: u32) -> bool {
	return place == X0 || place == d.held
}

load :: proc(d: ^Debug, reg, from: u32, width: u8 = 8, signed := false) {
	o := &d.o
	if from >= codegen.CONSTANT {
		rest := 64 - 8*uint(width)
		value := d.f.code[from-codegen.CONSTANT].value << rest
		value = signed ? value>>rest : i64(u64(value)>>rest)
		general := reg < V0 ? reg : value == 0 ? ZR : X16
		if general != ZR do constant(o, general, value)
		move(o, general, reg)
	} else if !in_x0(d, from) {
		base, offset := stack_word(d, from)
		memory(o, signed ? .Load_Signed : .Load, reg, base, offset, width)
	} else if width == 8 || reg >= V0 {
		move(o, X0, reg)
		return
	} else {
		extend(o, reg, X0, width, signed)
	}
	if reg == X0 do d.held = width == 8 ? from : X0
}

// Of what an instruction gave in x0, or another register's word. A value
// that only the next instruction reads stays in x0 alone.
save :: proc(d: ^Debug, reg, to: u32) {
	if to >= OUTGOING {
		base, offset := stack_word(d, to)
		memory(&d.o, .Store, reg, base, offset, 8)
	}
	if reg == X0 do d.held = to
	else if to == d.held do d.held = X0
}

// A register that has the value: x0 if it's there, or else this one. A
// constant of 0 has a register of its own, but not where that's the stack
// pointer, as in an address.
operand :: proc(d: ^Debug, reg, from: u32, zero := true) -> u32 {
	if zero && from >= codegen.CONSTANT && d.f.code[from-codegen.CONSTANT].value == 0 do return ZR
	if in_x0(d, from) do return X0
	load(d, reg, from)
	return reg
}

// Two operands, in x0 and x1 if neither is anywhere yet.
debug_pair :: proc(d: ^Debug, n: ^opt.Lab_Inst) -> (a, b: u32) {
	home := d.frame.home[:]
	first := in_x0(d, home[n.b]) ? X1 : X0
	a = operand(d, first, home[n.a], n.op != .Write)
	b = operand(d, X1-first, home[n.b])
	return
}

// to = a + b or a - b, with the flags. A small constant has room in it.
debug_add :: proc(d: ^Debug, n: ^opt.Lab_Inst, add: bool, size, to: u32) {
	if from := d.frame.home[n.b]; from >= codegen.CONSTANT {
		value := d.f.code[from-codegen.CONSTANT].value
		if value >= 0 && value < 4096 {
			a := operand(d, X0, d.frame.home[n.a], false)
			two(&d.o, (add ? ADDS_IMMEDIATE : SUBS_IMMEDIATE) &~ WIDE | size | u32(value)<<10, to, a)
			return
		}
	}
	a, b := debug_pair(d, n)
	three(&d.o, (add ? ADDS : SUBS) &~ WIDE | size, to, a, b)
}

// Whether an instruction can take the value of i from x0.
debug_takes :: proc(next: ^opt.Lab_Inst, i: int) -> bool {
	a, b := int(next.a) == i, int(next.b) == i
	#partial switch next.op {
	case .Store: return b
	case .Slot, .Return, .Some, .Read, .At, .Extend, .Convert, .When, .Unless: return a
	case .Pair: return a && !b
	case .Lt, .Le, .Gt, .Ge, .Eq, .Ne, .Ult, .Ule, .Add, .Sub, .Mul, .And, .Or, .Xor,
	     .Shl, .Shr, .Sar, .Wmul, .Div, .Udiv, .Rem, .Urem, .Write, .Offset, .Float:
		return a || b
	case .Call, .Call_Ptr, .Byte_At, .Panic:
		// debug_call first puts it everywhere it goes. But it reads the
		// address for a large result again after the call.
		takes := next.op == .Call_Ptr && a
		for kind, j in next.callee.params[:next.callee.count] {
			if kind == .Addr || int(next.args[j]) != i do continue
			if kind == .Sret do return false
			takes = true
		}
		return takes
	}
	return false
}

debug_symbol :: proc(d: ^Debug, reg: u32, name: cstring, weak := false) {
	debug_ref(d, name, ADR_GOT_PAGE, weak)
	word(&d.o, ADRP | reg)
	debug_ref(d, name, LD64_GOT_LO12_NC, weak)
	memory(&d.o, .Load, reg, reg, 0, 8)
}

debug_text :: proc(d: ^Debug, reg: u32, text: cstring, list: u8) {
	debug_ref(d, text, ADR_PREL_PG_HI21, text = list)
	word(&d.o, ADRP | reg)
	debug_ref(d, text, ADD_ABS_LO12_NC, text = list)
	two(&d.o, ADD_IMMEDIATE, reg, reg)
}

// The thread's pointer plus what the linker knows of the symbol's distance
// from it, all but its low twelve bits.
debug_thread :: proc(d: ^Debug, reg: u32, name: cstring) {
	word(&d.o, THREAD_POINTER | reg)
	debug_ref(d, name, TLSLE_ADD_TPREL_HI12)
	two(&d.o, ADD_IMMEDIATE | SHIFT_12, reg, reg)
}

debug_passes_on :: proc(d: ^Debug) {
	call := &d.f.code[len(d.f.code)-2]
	for j in int(d.f.sig.count) ..< int(call.callee.count) {
		from := &d.f.code[call.args[j]]
		if from.op == .Symbol do debug_symbol(d, u32(j), from.text[0])
		else do constant(&d.o, u32(j), from.value)
	}
	debug_ref(d, call.callee.name, JUMP26)
	word(&d.o, B)
}

debug_call :: proc(d: ^Debug, call: ^opt.Lab_Inst) -> opt.Problem {
	o, home := &d.o, d.frame.home[:]
	sig := call.callee
	switch short := codegen.shortcut(d.f, call); short {
	case .None:
	case .Null:
		constant(o, X0, 0)
		return nil
	case .Present, .Itself, .Is_Ok, .Is_Err, .Value:
		load(d, X0, home[call.args[0]])
		#partial switch short {
		case .Present:
			two(o, SUBS_IMMEDIATE, ZR, X0)
			set_if(o, X0, UNEQUAL)
		case .Is_Ok, .Is_Err:
			memory(o, .Load, X0, X0, 16, 1)
			two(o, SUBS_IMMEDIATE | u32(short == .Is_Err)<<10, ZR, X0)
			set_if(o, X0, EQUAL)
		case .Value: memory(o, .Load, X0, X0, 24, 8)
		}
		return nil
	}
	p := places(sig)
	// What's still in x0 first, as the others can go there.
	if call.op == .Call_Ptr do load(d, X9, home[call.a])
	held := d.held
	for first in ([2]bool{true, false}) {
		for kind, j in sig.params[:sig.count] {
			to := p.at[j]
			if kind == .Addr {
				if first do continue
				if j >= len(call.text) || call.text[j] == nil do return "missing address argument"
				debug_text(d, to, call.text[j], u8(1+j))
				continue
			}
			from := home[call.args[j]]
			if first != (from == X0 || from == held) do continue
			if to < OUTGOING {
				load(d, to, from)
			} else {
				base, offset := stack_word(d, to)
				memory(o, .Store, operand(d, X10, from), base, offset, 8)
			}
		}
	}
	d.held = X0
	// Linux has C pass what's in a variadic function's `...` like the rest.
	if call.value != 0 && (call.op == .Call || call.op == .Call_Ptr) && (call.value < 1 || call.value > 1+i64(sig.count)) do return "invalid variadic call"
	if call.op == .Call_Ptr {
		two(o, BLR, 0, X9)
	} else {
		debug_ref(d, sig.name, CALL26)
		word(o, BL)
	}
	if call.op == .Byte_At {
		two(o, SUBS_IMMEDIATE, ZR, X0)
		debug_branch(d, B_IF | LESS, call.target) // cleanup
		return nil
	}
	if sig.result == .Bool {
		extend(o, X0, X0, 1, false)
	} else if result(sig.result) == V0 {
		if sig.result == .F64_I64 do move(o, X0, X1)
		move(o, V0, X0)
	}
	// C returns nothing where it was told where to put the result, which is the value here.
	for kind, j in sig.params[:sig.count] do if kind == .Sret do load(d, X0, home[call.args[j]])
	return nil
}

debug_floats :: proc(d: ^Debug, n: ^opt.Lab_Inst) -> opt.Problem {
	o, home := &d.o, d.frame.home[:]
	size := proc(width: u16) -> u32 { return width == 4 ? 0 : DOUBLE }
	width, to := n.few[0], n.few[1]
	if n.op == .Convert {
		switch n.value {
		case 0:
			load(d, X0, home[n.a])
			two(o, SCVTF &~ DOUBLE | size(to), V0, X0)
		case 1:
			load(d, V0, home[n.a])
			two(o, FCVTZS &~ DOUBLE | size(width) | (to == 8 ? WIDE : 0), X0, V0)
			return nil
		case 2:
			load(d, width == to ? X0 : V0, home[n.a])
			if width == to do return nil
			two(o, to == 4 ? TO_FLOAT : TO_DOUBLE, V0, V0)
		case: return "invalid conversion"
		}
		width = to
	} else {
		// At most one of them is in x0, and the other stays out of it.
		load(d, V0, home[n.a])
		if n.a != n.b do load(d, V1, home[n.b])
		b := n.a == n.b ? V0 : V1
		switch n.value {
		case 0 ..< 4:
			ops := [4]u32{FADD, FSUB, FMUL, FDIV}
			three(o, ops[n.value] &~ DOUBLE | size(width), V0, V0, b)
		case 4 ..< 8:
			// Each is false if either isn't a number, but for the last.
			conditions := [4]u32{NEGATIVE, LESS_EQUAL_UNSIGNED, EQUAL, UNEQUAL}
			three(o, FCMP &~ DOUBLE | size(width), 0, V0, b)
			set_if(o, X0, conditions[n.value-4])
			return nil
		case: return "invalid floating-point operation"
		}
	}
	if width == 4 do two(o, 0x1e260000, X0, V0) // fmov w0,s0
	else do move(o, V0, X0)
	return nil
}

debug_function :: proc(run: ^codegen.Debug_Run, frame: ^codegen.Frame, f: ^opt.Lab_Fn, index: int) -> opt.Problem {
	text, rets, refs, rows := len(run.o.text), len(run.o.rets), len(run.refs), len(run.rows)
	for far in ([2]bool{false, true}) {
		d := Debug{run = run, frame = frame, f = f, far = far}
		if reached := debug_body(&d, index) or_return; reached do return nil
		// Only an enormous function gets here.
		resize(&run.o.text, text)
		resize(&run.o.rets, rets)
		resize(&run.refs, refs)
		resize(&run.rows, rows)
	}
	return "branch out of range"
}

debug_body :: proc(d: ^Debug, index: int) -> (reached: bool, problem: opt.Problem) {
	o, f, frame, code := &d.o, d.f, d.frame, d.f.code
	start := len(o.text)
	codegen.first_row(d.run, f)
	if codegen.passes_on(f, ARGUMENTS) {
		debug_passes_on(d)
		return true, nil
	}
	d.written[index].framed = true
	p := places(&f.sig, true)
	size := codegen.debug_frame(frame, f, &p, V0, true, places, debug_takes) or_return
	d.size = i64(size)
	home := frame.home[:]
	enter(o, size)
	for at, i in p.at[:f.sig.count] do if at < OUTGOING do save(d, at, frame.param[i])
	codegen.fit(&frame.positions, len(code))
	clear(&frame.jumps)
	if d.lines != nil do append(&d.rows, codegen.Row{u32(len(o.text)-start), d.line})
	for i := 0; i < len(code); i += 1 {
		frame.positions[i] = len(o.text)
		if frame.target[i] do d.held = X0
		codegen.next_row(d.run, f, start, i)
		n := &code[i]
		op := n.op
		width := n.few[0]
		switch op {
		case .Loop, .Defer_Push, .Const: continue
		case .Arg:
			if f.sig.params[n.a] != .Bool do continue
			load(d, X0, frame.param[n.a], 1) // only the low byte is defined
		case .Literal:
			debug_symbol(d, X0, n.text[0])
			memory(o, .Load, X0, X0, 0, 8)
		case .Load: load(d, X0, home[n.a])
		case .Slot:
			save(d, operand(d, X0, home[n.a]), home[i])
			continue
		case .Store: save(d, operand(d, X0, home[n.b]), home[n.a])
		case .Read, .Write:
			if !fits32(n.value) do return false, "offset too large"
			if width != 1 && width != 2 && width != 4 && width != 8 do return false, "invalid memory width"
			if op == .Write {
				a, b := debug_pair(d, n)
				memory(o, .Store, b, a, n.value, u8(width))
				continue
			}
			if n.kind == .Bool && width != 1 do return false, "invalid bool width"
			load(d, X0, home[n.a])
			signed := n.few[1] != 0 && width != 8
			if n.few[2] != 0 {
				add_constant(o, X0, X0, n.value)
				two(o, LDAR | exclusive(width), X0, X0)
				if signed do extend(o, X0, X0, u8(width), true)
			} else {
				memory(o, signed ? .Load_Signed : .Load, X0, X0, n.value, u8(width))
			}
		case .Offset:
			if !fits32(n.value) do return false, "invalid scale"
			a, b := debug_pair(d, n)
			if n.value == 1 || n.value == -1 {
				three(o, n.value == 1 ? ADD : SUB, X0, a, b)
			} else {
				constant(o, X9, n.value)
				three(o, MADD | (a & 31)<<10, X0, b, X9)
			}
		case .And, .Or, .Xor, .Wmul, .Shl, .Shr, .Sar, .Div, .Udiv:
			ops := #partial [opt.Lab_Opcode]u32{
				.And = AND, .Or = ORR, .Xor = EOR, .Wmul = MUL, .Shl = LSL, .Shr = LSR, .Sar = ASR, .Div = SDIV, .Udiv = UDIV,
			}
			a, b := debug_pair(d, n)
			three(o, ops[op], X0, a, b)
		case .Rem, .Urem:
			a, b := debug_pair(d, n)
			three(o, op == .Rem ? SDIV : UDIV, X9, a, b)
			three(o, MSUB | (a & 31)<<10, X0, X9, b) // a - a/b * b
		case .At:
			if !fits32(n.value) do return false, "offset too large"
			load(d, X0, home[n.a])
			add_constant(o, X0, X0, n.value)
		case .Extend:
			if width != 1 && width != 2 && width != 4 do return false, "invalid extension"
			load(d, X0, home[n.a], u8(width), n.value != 0)
		case .Float, .Convert: debug_floats(d, n) or_return
		case .Swap, .Cas:
			if width != 1 && width != 2 && width != 4 && width != 8 do return false, "invalid atomic width"
			load(d, X9, home[n.a])
			load(d, X1, home[n.b])
			if op == .Cas do load(d, X10, home[n.few[1]], u8(width))
			debug_exchange(o, width, op == .Cas, n.value != 0)
		case .Trap:
			word(o, BREAK)
			continue
		case .Symbol:
			if n.value == 2 {
				debug_thread(d, X0, n.text[0])
				debug_ref(d, n.text[0], TLSLE_ADD_TPREL_LO12_NC)
				two(o, ADD_IMMEDIATE, X0, X0)
			} else {
				debug_symbol(d, X0, n.text[0], n.value == 1)
			}
		case .Text: debug_text(d, X0, n.text[0], 2)
		case .Jump: debug_branch(d, B, n.target)
		case .Lt, .Le, .Gt, .Ge, .Eq, .Ne, .Ult, .Ule:
			conditions := #partial [opt.Lab_Opcode]u32{
				.Lt = LESS, .Le = LESS_EQUAL, .Gt = GREATER, .Ge = GREATER_EQUAL, .Eq = EQUAL, .Ne = UNEQUAL, .Ult = NO_CARRY, .Ule = LESS_EQUAL_UNSIGNED,
			}
			debug_add(d, n, false, WIDE, ZR)
			// A following branch can read the flags directly.
			if frame.last[i] == i+1 && !frame.target[i+1] {
				next := &code[i+1]
				if (next.op == .When || next.op == .Unless) && int(next.a) == i {
					debug_branch(d, B_IF | conditions[op] ~ u32(next.op == .Unless), next.target)
					i += 1
					continue
				}
			}
			set_if(o, X0, conditions[op])
		case .Add, .Sub, .Mul: debug_checked(d, n)
		case .When, .Unless:
			debug_branch(d, (op == .When ? CBNZ : CBZ) | operand(d, X0, home[n.a]), n.target)
		case .Guard:
			debug_thread(d, X9, "sl_unwinding")
			debug_ref(d, "sl_unwinding", TLSLE_LDST8_TPREL_LO12_NC)
			memory(o, .Load, X9, X9, 0, 1)
			debug_branch(d, CBNZ | X9, n.target)
		case .Call, .Call_Ptr, .Byte_At, .Panic: debug_call(d, n) or_return
		case .Payload:
			kind := code[n.a].callee.result
			save(d, kind == .F64_I64 ? X1 : result(kind, true), home[i])
			continue
		case .Room: add_constant(o, X0, SP, d.size + i64(frame.room[i]))
		case .Pair:
			load(d, result(f.sig.result), home[n.a])
			load(d, result(f.sig.result, true), home[n.b])
			leave(o, start, size)
		case .Return, .Some, .None, .Unwind:
			if op == .Return {
				if f.sig.result != .Void do load(d, result(f.sig.result), home[n.a])
			} else {
				if op == .Some do load(d, X1, home[n.a])
				else do constant(o, X1, 0)
				constant(o, X0, i64(op == .None))
			}
			leave(o, start, size)
		case: return false, "unknown native opcode"
		}
		if n.kind != .Void do save(d, X0, home[i])
	}
	for j in frame.jumps {
		if int(j.target) >= len(code) do return false, "invalid branch target"
		by := (frame.positions[j.target]-j.at)/4
		branch := (^u32)(&o.text[j.at])
		if branch^ == B {
			branch^ |= u32(by) & (1<<26-1)
		} else {
			if by < -1<<18 || by >= 1<<18 do return false, nil
			branch^ |= u32(by) & (1<<19-1) << 5
		}
	}
	return true, nil
}

fits32 :: proc(n: i64) -> bool { return n == i64(i32(n)) }

// The size of a plain load or store, as the atomic ones take it.
exclusive :: proc(width: u16) -> u32 {
	return width == 1 ? 0 : width == 2 ? 1<<30 : width == 4 ? 2<<30 : 3<<30
}

// x0 = the value at x9, which becomes x1, or has it added, or becomes it
// if it's x10. Another thread's write in between has it start again. The
// instructions that do it at once aren't in every ARM64 processor.
debug_exchange :: proc(o: ^Object, width: u16, cas, add: bool) {
	again := len(o.text)
	two(o, LDAXR | exclusive(width), X0, X9)
	to := X1
	if cas {
		three(o, SUBS, ZR, X0, X10)
		word(o, B_IF | UNEQUAL | 3<<5)
	} else if add {
		to = X11
		three(o, ADD, X11, X0, X1)
	}
	three(o, STLXR | exclusive(width), to, X9, X12)
	word(o, CBNZ &~ WIDE | u32((again-len(o.text))/4 & (1<<19-1))<<5 | X12)
}

// x0 = a op b, or a branch to the target where that doesn't fit.
debug_checked :: proc(d: ^Debug, n: ^opt.Lab_Inst) {
	o := &d.o
	wide := n.few[0] != 4
	signed := wide || n.few[1] != 0
	condition := UNEQUAL
	if n.op != .Mul {
		debug_add(d, n, n.op == .Add, wide ? WIDE : 0, X0)
		condition = signed ? OVERFLOW : n.op == .Add ? CARRY : NO_CARRY
	} else if a, b := debug_pair(d, n); wide {
		// The high half has to be all copies of the low one's sign.
		three(o, SMULH, X9, a, b)
		three(o, MUL, X0, a, b)
		three(o, SUBS | 2<<22 | 63<<10, ZR, X9, X0) // cmp x9,x0,asr #63
	} else {
		three(o, signed ? SMULL : UMULL, X0, a, b)
		three(o, SUBS | 1<<21 | (signed ? 6 : 2)<<13, ZR, X0, X0) // cmp x0,w0,sxtw, or uxtw
	}
	debug_branch(d, B_IF | condition, n.target)
	if !wide && signed && n.op != .Mul do extend(o, X0, X0, 4, true)
}
