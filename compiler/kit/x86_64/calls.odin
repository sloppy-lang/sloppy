package x86_64

import "core:fmt"
import "../../opt"
import "../codegen"

// Values with no home: remake one as late as needed, in an integer
// register that a following instruction or move can read.
remake :: proc(w: ^Writer, id: Id, reg: u32) {
	o, i := w.o, &w.insts[id]
	#partial switch i.op {
	case .Const: immediate(o, reg, i.imm)
	case .Room: ins(o, 0x8d, reg, indirect(BP, w.values[id].at))
	case .Text: text_address(o, reg, string(opt.name_of(w.f, id)))
	case .Literal, .Symbol:
		name := string(opt.name_of(w.f, id))
		if .Thread in i.flags {
			s := symbol(o, name)
			o.symbols[s].info = 0x16 // STB_GLOBAL | STT_TLS
			emit_byte(o, 0x64)
			rex(o, true, reg, 0)
			emit_byte(o, 0x8b)
			emit_byte(o, 4 | ((reg & 7) << 3))
			emit_byte(o, 0x25)
			put(&o.text, i32(0)) // mov %fs:0, reg
			rex(o, true, reg, 0)
			emit_byte(o, 0x03)
			emit_byte(o, 5 | ((reg & 7) << 3))
			reference(o, name, GOTTPOFF)
			return
		}
		rex(o, true, reg, 0)
		emit_byte(o, 0x8b)
		emit_byte(o, 5 | ((reg & 7) << 3))
		reference(o, name, REX_GOTPCRELX, .Weak in i.flags)
		if i.op == .Literal do ins(o, 0x8b, reg, indirect(reg))
	case:
		w.problem = fmt.aprintf("no home for %s", opt.OP_INFOS[i.op].name)
	}
}

get :: proc(w: ^Writer, id: Id, reg: u32) {
	if w.values[id].home == ABSENT do remake(w, id, reg)
	else do move(w.o, w.values[id].home, reg)
}

reg_of :: proc(w: ^Writer, id: Id, spare: u32) -> u32 {
	if integer(w.values[id].home) do return w.values[id].home
	get(w, id, spare)
	return spare
}

destination :: proc(w: ^Writer, id: Id) -> u32 {
	home := w.values[id].home
	return integer(home) ? home : AX
}

source :: proc(w: ^Writer, id: Id, spare: u32) -> RM {
	home := w.values[id].home
	if home != ABSENT && !vector_reg(home) do return operand(home)
	get(w, id, spare)
	return direct(spare)
}

save :: proc(w: ^Writer, id: Id, reg: u32) {
	if w.values[id].uses == 0 do return
	home := w.values[id].home
	move(w.o, reg, home)
	if w.opts.check do w.state[home] = id
}

// Read every source before overwriting it. A constant, address or text
// can go straight to its destination once other moves have finished.
give :: proc(w: ^Writer, id: Id, to: u32) {
	if w.values[id].home == ABSENT do append(&w.after, Make{id, to})
	else do codegen.add(&w.moves, w.values[id].home, to)
}

move_all :: proc(w: ^Writer, spare := R11) {
	codegen.run(&w.moves, spare, w, proc(w: ^Writer, from, to: u32) {
		move(w.o, from, to)
		if w.opts.check do w.state[to] = w.state[from]
	})
	for m in w.after {
		// Only an indirect call now has something in R11. Then AX is free.
		reg := integer(m.to) ? m.to : spare == R11 ? R11 : AX
		remake(w, m.value, reg)
		move(w.o, reg, m.to)
		if w.opts.check do w.state[m.to] = m.value
	}
	clear(&w.after)
}

parameters :: proc(w: ^Writer) {
	p := places(&w.f.sig, true)
	for id in w.params {
		from := p.at[w.insts[id].imm]
		if w.opts.check do w.state[from] = id
		codegen.add(&w.moves, from, w.values[id].home)
	}
	move_all(w)
	for id in w.params {
		home := w.values[id].home
		if w.opts.check do expect(w, id, home)
		if w.insts[id].kind != .Bool do continue
		// Only the low byte of a Bool is defined across a call.
		reg := integer(home) ? home : AX
		ins(w.o, 0x0fb6, reg, operand(home), false, true)
		move(w.o, reg, home)
	}
}

call :: proc(w: ^Writer, step: ^Step) {
	id := step.id
	// What's in registers that the call overwrites and is needed after it.
	for a := w.scan.calls[step.call].across; a != 0; a = w.scan.across[a].next {
		r := &w.scan.ranges[w.scan.across[a].id]
		if w.opts.check {
			expect(w, w.scan.across[a].id, r.home)
			w.state[r.slot] = w.scan.across[a].id
		}
		move(w.o, r.home, r.slot)
	}
	o, i := w.o, &w.insts[id]
	c := opt.get_call(w.f, i)
	sig := c.sig
	p := places(sig)
	args := c.args[:sig.count]
	if i.op == .Call_Ptr do give(w, i.a, R11)
	for arg, k in args do if arg != NONE do give(w, arg, p.at[k])
	move_all(w, i.op == .Call_Ptr ? XMM15 : R11)
	other := w.values[id].second
	if w.opts.check {
		if i.op == .Call_Ptr do expect(w, i.a, R11)
		for arg, k in args do if arg != NONE do expect(w, arg, p.at[k])
		forget(w, CALLER_SAVED)
		if w.values[id].uses != 0 do w.state[result(sig.result)] = id
		if other != NONE do w.state[result(sig.result, true)] = other
	}
	for text, k in c.text {
		if text == nil do break
		text_address(o, ARGUMENTS[k], string(text))
	}
	if c.variadic != 0 do immediate(o, AX, i64(p.xmms))
	if i.op == .Call_Ptr {
		append(&o.text, "\x41\xff\xd3") // call *%r11
	} else {
		emit_byte(o, w.framed ? 0xe8 : 0xe9) // call or tail jump
		reference(o, string(sig.name), PLT32)
		if !w.framed do return
	}
	if w.values[id].uses != 0 {
		if sig.result == .Bool do ins(o, 0x0fb6, AX, direct(AX), false)
		codegen.add(&w.moves, result(sig.result), w.values[id].home)
	}
	if w.values[other].uses != 0 do codegen.add(&w.moves, result(sig.result, true), w.values[other].home)
	move_all(w)
	for a := w.scan.calls[step.call].across; a != 0; a = w.scan.across[a].next {
		r := &w.scan.ranges[w.scan.across[a].id]
		move(w.o, r.slot, r.home)
		if w.opts.check {
			expect(w, w.scan.across[a].id, r.slot)
			w.state[r.home] = w.scan.across[a].id
		}
	}
	if w.opts.check {
		if w.values[id].uses != 0 do expect(w, id, w.values[id].home)
		if w.values[other].uses != 0 do expect(w, other, w.values[other].home)
	}
}

// Without rooms, spills, saved registers or stack arguments in either
// direction, the return address can stay where it is. Every call has
// to give exactly the result the caller expects, with no guard or
// cleanup left. Retain and release often jump to a common return.
tail_calls_only :: proc(w: ^Writer) -> bool {
	for step in w.steps {
		i := &w.insts[step.id]
		if i.op == .Call_Ptr do return false
		if i.op != .Call do continue
		b := i.block
		code := w.blocks[b].code.items
		if code[len(code)-2] != step.id || opt.get_call(w.f, i).sig.result != w.f.sig.result do return false
		if opt.end_of(w.f, b).op == .Jump {
			way := &w.blocks[b].out[0]
			b = w.target[way.to]
			if len(way.args) != 0 || len(w.blocks[b].code.items) != 1 do return false
		}
		end := opt.end_of(w.f, b)
		if end.op != .Return || end.a != (w.f.sig.result == .Void ? NONE : step.id) do return false
	}
	return true
}
