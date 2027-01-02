package x86_64

import "core:strings"
import "../../opt"
import "../codegen"

Debug_Run :: codegen.Debug_Run
Frame :: codegen.Frame

debug_ref :: proc(run: ^Debug_Run, name: cstring, kind: u32, weak := false, text: u8 = 0) {
	append(&run.refs, codegen.Debug_Ref{
		name = name, at = len(run.o.text), kind = kind, addend = kind == TPOFF32 ? 0 : -4,
		weak = weak, thread = kind == TPOFF32 || kind == GOTTPOFF, text = text,
	})
	put(&run.o.text, i32(0))
}

debug_jump :: proc(o: ^Object, frame: ^Frame, target: u16, cc: u32 = ABSENT) {
	append(&frame.jumps, codegen.Debug_Jump{branch(o, cc), u32(target)})
}

// Whether an instruction starts by loading the value of i into rax.
debug_takes :: proc(next: ^opt.Lab_Inst, i: int) -> bool {
	#partial switch next.op {
	case .Store: return int(next.b) == i
	case .Slot, .Return, .Read, .At, .Extend: return int(next.a) == i
	case .Lt, .Le, .Gt, .Ge, .Eq, .Ne, .Ult, .Ule, .Add, .Sub, .Mul, .And, .Or, .Xor,
	     .Shl, .Shr, .Sar, .Wmul, .Div, .Udiv, .Rem, .Urem:
		return int(next.a) == i && int(next.b) != i
	}
	return false
}

debug_constant :: proc(o: ^Object, reg: u32, value: i64) {
	wide := value != i64(u32(value))
	rex(o, wide, 0, reg)
	emit_byte(o, 0xb8 | (reg & 7))
	if wide do put(&o.text, value)
	else do put(&o.text, i32(value))
}

// A wrapper that passes its arguments on in their original registers,
// followed only by constants and addresses, can jump without a frame.
passes_on :: proc(run: ^Debug_Run, f: ^opt.Lab_Fn) -> bool {
	argc, at := int(f.sig.count), len(f.code)-2
	if argc > len(ARGUMENTS) || at < argc || at > argc+len(ARGUMENTS) do return false
	call, done := &f.code[at], &f.code[at+1]
	if call.op != .Call || done.op != .Return || call.value != 0 || !opt.lab_has_signature(call) do return false
	callee := call.callee
	if int(callee.count) < argc || int(callee.count) > len(ARGUMENTS) || callee.result != f.sig.result do return false
	if callee.result != .Void {
		if callee.result != .I64 && callee.result != .Obj && callee.result != .Str || int(done.a) != at do return false
	}
	if callee.count != 0 && call.args == nil do return false
	target := string(callee.name)
	if strings.has_prefix(target, "lab_ref_") || strings.has_prefix(target, "lab_result_") do return false
	for kind, i in f.sig.params[:argc] {
		if kind == .Bool || kind >= .F64 || f.code[i].op != .Arg || int(f.code[i].a) != i || int(call.args[i]) != i do return false
	}
	for &inst in f.code[argc:at] {
		if inst.op != .Const && (inst.op != .Symbol || inst.value != 0 || !opt.lab_named(inst.text[0])) do return false
	}
	for kind, j in callee.params[:callee.count] {
		if kind >= .Addr || j >= argc && (int(call.args[j]) < argc || int(call.args[j]) >= at) do return false
	}
	for j in argc ..< int(callee.count) {
		from, reg := &f.code[call.args[j]], ARGUMENTS[j]
		if from.op == .Symbol {
			rex(&run.o, true, reg, 0)
			append(&run.o.text, 0x8b, u8(5 | ((reg & 7)<<3)))
			debug_ref(run, from.text[0], REX_GOTPCRELX)
		} else {
			debug_constant(&run.o, reg, from.value)
		}
	}
	emit_byte(&run.o, 0xe9)
	debug_ref(run, callee.name, PLT32)
	return true
}

debug_float :: proc(o: ^Object, reg, slot: u32, save: bool, width: u16 = 8) {
	emit_byte(o, width == 4 ? 0xf3 : 0xf2)
	ins(o, save ? 0x0f11 : 0x0f10, reg, operand(slot), false)
}

// Shortcuts for reserved calls after verification. Get and cast still
// need the runtime's retain; some transfers ownership.
shortcut :: proc(o: ^Object, f: ^opt.Lab_Fn, call: ^opt.Lab_Inst, home: []u32) -> bool {
	sig := call.callee
	if call.kind != sig.result || sig.name == nil || (^u8)(sig.name)^ != 'l' do return false
	if sig.count == 0 && call.kind == .Obj && sig.name == "lab_ref_none" {
		append(&o.text, "\x31\xc0")
		return true
	}
	if sig.count != 1 || call.kind == .Void || sig.params[0] == .Addr || f.code[call.args[0]].kind != sig.params[0] do return false
	name := string(sig.name)
	param, from := sig.params[0], home[call.args[0]]
	switch {
	case call.kind == .Bool && param == .Obj && name == "lab_ref_present":
		append(&o.text, "\x31\xc0")
		group(o, 7, operand(from), 0)
		append(&o.text, "\x0f\x95\xc0")
	case call.kind == .Obj && (param == .Obj && name == "lab_ref_some_obj" || param == .Str && name == "lab_ref_some_str"):
		move(o, from, AX)
	case call.kind == .Bool && param == .Obj && (name == "lab_result_is_ok" || name == "lab_result_is_err"):
		move(o, from, AX)
		compare_immediate(o, indirect(AX, 16), 1, i64(name == "lab_result_is_err"))
		append(&o.text, "\x0f\x94\xc0\x0f\xb6\xc0")
	case call.kind == .I64 && param == .Obj && name == "lab_result_get_i64":
		move(o, from, AX)
		ins(o, 0x8b, AX, indirect(AX, 24))
	case: return false
	}
	return true
}

debug_call :: proc(run: ^Debug_Run, frame: ^Frame, f: ^opt.Lab_Fn, call: ^opt.Lab_Inst) -> opt.Problem {
	o, home := &run.o, frame.home[:]
	if call.op == .Call && shortcut(o, f, call, home) do return nil
	sig := call.callee
	p := places(sig)
	for kind, j in sig.params[:sig.count] {
		to := p.at[j]
		if kind == .Addr {
			if j >= len(call.text) || call.text[j] == nil do return "missing address argument"
			append(&o.text, 0x48, 0x8d, u8(5 | (to << 3)))
			debug_ref(run, call.text[j], PC32, text = u8(1+j))
			continue
		}
		from := home[call.args[j]]
		if integer(to) {
			move(o, from, to)
		} else if vector_reg(to) {
			debug_float(o, to, from, false)
		} else {
			move(o, from, AX)
			dest := operand(to)
			dest.displaced = true
			ins(o, 0x89, AX, dest)
		}
	}
	if call.op == .Call_Ptr do move(o, home[call.a], R11)
	if call.value != 0 && (call.op == .Call || call.op == .Call_Ptr) {
		if call.value < 1 || call.value > 1+i64(sig.count) do return "invalid variadic call"
		debug_constant(o, AX, i64(p.floats))
	}
	if call.op == .Call_Ptr {
		append(&o.text, "\x41\xff\xd3")
	} else {
		emit_byte(o, 0xe8)
		debug_ref(run, sig.name, PLT32)
	}
	if call.op == .Byte_At {
		append(&o.text, "\x48\x85\xc0")
		debug_jump(o, frame, call.target, 8) // js cleanup
	} else if sig.result == .Bool {
		append(&o.text, "\x48\x0f\xb6\xc0")
	} else if result(sig.result) == XMM0 {
		if sig.result == .F64_I64 do append(&o.text, "\x48\x89\xc2")
		move(o, XMM0, AX)
	}
	return nil
}

debug_floats :: proc(o: ^Object, inst: ^opt.Lab_Inst, home: []u32) -> opt.Problem {
	width, to := inst.few[0], inst.few[1]
	a := home[inst.a]
	if inst.op == .Convert {
		if inst.value == 2 && width == to {
			move(o, a, AX)
			return nil
		}
		emit_byte(o, (inst.value != 0 ? width : to) == 4 ? 0xf3 : 0xf2)
		switch inst.value {
		case 0: ins(o, 0x0f2a, XMM0, operand(a))
		case 1:
			ins(o, 0x0f2c, AX, operand(a), to == 8)
			return nil
		case 2: ins(o, 0x0f5a, XMM0, operand(a), false)
		case: return "invalid conversion"
		}
		width = to
	} else if inst.value >= 0 && inst.value < 4 {
		ops := [4]u32{0x0f58, 0x0f5c, 0x0f59, 0x0f5e}
		debug_float(o, XMM0, a, false, width)
		emit_byte(o, width == 4 ? 0xf3 : 0xf2)
		ins(o, ops[inst.value], XMM0, operand(home[inst.b]), false)
	} else {
		// a < b is b > a, false if either isn't a number.
		b := home[inst.b]
		if inst.value < 6 do a, b = b, a
		debug_float(o, XMM0, a, false, width)
		if width == 8 do emit_byte(o, 0x66)
		ins(o, 0x0f2e, XMM0, operand(b), false)
		switch inst.value {
		case 4: append(&o.text, "\x0f\x97\xc0")
		case 5: append(&o.text, "\x0f\x93\xc0")
		case 6: append(&o.text, "\x0f\x94\xc0\x0f\x9b\xc1\x20\xc8") // sete and setnp
		case 7: append(&o.text, "\x0f\x95\xc0\x0f\x9a\xc1\x08\xc8") // setne or setp
		case: return "invalid floating-point operation"
		}
		append(&o.text, "\x0f\xb6\xc0")
		return nil
	}
	emit_byte(o, 0x66)
	ins(o, 0x0f7e, XMM0, direct(AX), width == 8)
	return nil
}

debug_function :: proc(run: ^Debug_Run, frame: ^Frame, f: ^opt.Lab_Fn, index: int) -> opt.Problem {
	o, code := &run.o, f.code
	start := len(o.text)
	debug := run.lines != nil
	line: u32
	if debug {
		if f.lines != nil {
			for l in f.lines[:len(code)] {
				line = l
				if line != 0 do break
			}
		}
		append(&run.rows, codegen.Row{0, line})
	}
	if passes_on(run, f) do return nil
	run.written[index].framed = true
	p := places(&f.sig, true)
	size := codegen.debug_frame(frame, f, &p, XMM0, places, debug_takes) or_return
	home := frame.home[:]
	enter(o, size, 0)
	for at, i in p.at[:f.sig.count] {
		if integer(at) do move(o, at, frame.param[i])
		else if vector_reg(at) do debug_float(o, at, frame.param[i], true)
	}
	codegen.fit(&frame.positions, len(code))
	clear(&frame.jumps)
	if debug do append(&run.rows, codegen.Row{u32(len(o.text)-start), line})
	for i := 0; i < len(code); i += 1 {
		frame.positions[i] = len(o.text)
		if debug && f.lines != nil && f.lines[i] != 0 && f.lines[i] != line {
			line = f.lines[i]
			last := &run.rows[len(run.rows)-1]
			here := u32(len(o.text)-start)
			if last.offset == here do last.line = line
			else do append(&run.rows, codegen.Row{here, line})
		}
		n := &code[i]
		a, b, op := n.a, n.b, n.op
		width := n.few[0]
		switch op {
		case .Loop, .Defer_Push: continue
		case .Arg:
			if f.sig.params[a] != .Bool do continue
			ins(o, 0x0fb6, AX, operand(frame.param[a])) // only the low byte is defined
		case .Const: debug_constant(o, AX, n.value)
		case .Literal:
			append(&o.text, "\x48\x8b\x05")
			debug_ref(run, n.text[0], GOTPCREL)
			append(&o.text, "\x48\x8b\x00")
		case .Slot, .Load: move(o, home[a], AX)
		case .Store:
			move(o, home[b], AX)
			move(o, AX, home[a])
		case .Read, .Write:
			if !fits32(n.value) do return "offset too large"
			if width != 1 && width != 2 && width != 4 && width != 8 do return "invalid memory width"
			move(o, home[a], AX)
			mem := indirect(AX, i32(n.value))
			mem.displaced = true
			if op == .Read {
				if n.kind == .Bool && width != 1 do return "invalid bool width"
				extend(o, AX, mem, u8(width), n.few[1] != 0)
			} else {
				move(o, home[b], CX)
				store_reg(o, mem, CX, u8(width))
			}
		case .Offset:
			if !fits32(n.value) do return "invalid scale"
			if n.value == 1 || n.value == -1 {
				move(o, home[a], AX)
				ins(o, n.value == 1 ? 0x03 : 0x2b, AX, operand(home[b]))
			} else {
				ins(o, 0x69, AX, operand(home[b]))
				put(&o.text, i32(n.value))
				ins(o, 0x03, AX, operand(home[a]))
			}
		case .And, .Or, .Xor, .Wmul:
			move(o, home[a], AX)
			ins(o, op == .And ? 0x23 : op == .Or ? 0x0b : op == .Xor ? 0x33 : 0x0faf, AX, operand(home[b]))
		case .Shl, .Shr, .Sar:
			move(o, home[a], AX)
			move(o, home[b], CX)
			ins(o, 0xd3, op == .Shl ? 4 : op == .Shr ? 5 : 7, direct(AX))
		case .Div, .Rem, .Udiv, .Urem:
			signed := op == .Div || op == .Rem
			move(o, home[a], AX)
			if signed do append(&o.text, "\x48\x99")
			else do append(&o.text, "\x31\xd2")
			ins(o, 0xf7, signed ? 7 : 6, operand(home[b]))
			if op == .Rem || op == .Urem do append(&o.text, "\x48\x89\xd0")
		case .At:
			if !fits32(n.value) do return "offset too large"
			move(o, home[a], AX)
			append(&o.text, "\x48\x05")
			put(&o.text, i32(n.value))
		case .Extend:
			if width != 1 && width != 2 && width != 4 do return "invalid extension"
			extend(o, AX, operand(home[a]), u8(width), n.value != 0)
		case .Float, .Convert: debug_floats(o, n, home) or_return
		case .Swap, .Cas:
			if width != 1 && width != 2 && width != 4 && width != 8 do return "invalid atomic width"
			move(o, home[a], R11)
			cas := op == .Cas
			reg := cas ? CX : AX
			move(o, home[b], reg)
			if cas do move(o, home[n.few[1]], AX)
			exchange(o, reg, u8(width), cas, n.value != 0)
			if width < 4 do extend(o, AX, direct(AX), u8(width), false)
			if cas && width == 4 do append(&o.text, "\x89\xc0")
		case .Trap:
			append(&o.text, "\x0f\x0b")
			continue
		case .Symbol:
			if n.value == 2 {
				append(&o.text, "\x64\x48\x8b\x04\x25\x00\x00\x00\x00\x48\x03\x05")
				debug_ref(run, n.text[0], GOTTPOFF)
			} else {
				append(&o.text, "\x48\x8b\x05")
				debug_ref(run, n.text[0], REX_GOTPCRELX, n.value == 1)
			}
		case .Text:
			append(&o.text, "\x48\x8d\x05")
			debug_ref(run, n.text[0], PC32, text = 2)
		case .Jump: debug_jump(o, frame, n.target)
		case .Lt, .Le, .Gt, .Ge, .Eq, .Ne, .Ult, .Ule:
			conditions := [8]u32{12, 14, 15, 13, 4, 5, 2, 6}
			cc := conditions[op >= .Ult ? 6+u8(op)-u8(opt.Lab_Opcode.Ult) : u8(op)-u8(opt.Lab_Opcode.Lt)]
			move(o, home[a], AX)
			ins(o, 0x3b, AX, operand(home[b]))
			// A following branch can read the flags directly.
			if frame.last[i] == i+1 && !frame.target[i+1] {
				next := &code[i+1]
				if (next.op == .When || next.op == .Unless) && int(next.a) == i {
					debug_jump(o, frame, next.target, cc ~ u32(next.op == .Unless))
					i += 1
					continue
				}
			}
			append(&o.text, 0x0f, 0x90 | u8(cc), 0xc0, 0x48, 0x0f, 0xb6, 0xc0)
		case .Add, .Sub, .Mul:
			move(o, home[a], AX)
			wide := width != 4
			signed := wide || n.few[1] != 0
			if op == .Mul && !signed {
				ins(o, 0xf7, 4, operand(home[b]), false)
			} else {
				ins(o, op == .Add ? 0x03 : op == .Sub ? 0x2b : 0x0faf, AX, operand(home[b]), wide)
			}
			debug_jump(o, frame, n.target, signed ? OVERFLOW : CARRY)
			if !wide && signed do append(&o.text, "\x48\x63\xc0")
		case .When, .Unless:
			group(o, 7, operand(home[a]), 0)
			debug_jump(o, frame, n.target, op == .When ? UNEQUAL : EQUAL)
		case .Guard:
			append(&o.text, "\x64\x80\x3c\x25") // cmpb $0,%fs:sl_unwinding
			debug_ref(run, "sl_unwinding", TPOFF32)
			emit_byte(o, 0)
			debug_jump(o, frame, n.target, UNEQUAL)
		case .Call, .Call_Ptr, .Byte_At, .Panic: debug_call(run, frame, f, n) or_return
		case .Payload:
			kind := code[a].callee.result
			if kind == .Pair_F64 || kind == .F64_F64 do debug_float(o, result(kind, true), home[i], true)
			else do move(o, DX, home[i])
			continue
		case .Room: ins(o, 0x8d, AX, indirect(BP, frame.room[i]))
		case .Pair:
			for word, j in ([2]u16{a, b}) {
				reg := result(f.sig.result, j == 1)
				if vector_reg(reg) do debug_float(o, reg, home[word], false)
				else do move(o, home[word], reg)
			}
			leave(o, start, 0, 0)
		case .Return, .Some, .None, .Unwind:
			if op == .Return {
				if f.sig.result != .Void do move(o, home[a], AX)
				if f.sig.result == .F64 do move(o, AX, XMM0)
			} else {
				debug_constant(o, AX, i64(op == .None))
				if op == .Some do move(o, home[a], DX)
				else do append(&o.text, "\x31\xd2")
			}
			leave(o, start, 0, 0)
		case: return "unknown native opcode"
		}
		if n.kind != .Void do move(o, AX, home[i])
	}
	for j in frame.jumps {
		if int(j.target) >= len(code) do return "invalid branch target"
		patch(o.text[:], j.at, i32(frame.positions[j.target]-j.at-4))
	}
	return nil
}
