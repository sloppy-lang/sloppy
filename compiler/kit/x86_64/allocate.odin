package x86_64

import "base:intrinsics"
import "core:fmt"
import "core:mem"
import "../../opt"
import "../codegen"

// A constant or address can be made wherever it's used. A parameter
// also floats, but the register it arrived in can be overwritten.
remade :: proc(w: ^Writer, id: Id) -> bool {
	op := w.insts[id].op
	return opt.has(op, {.Floating}) && op != .Param
}

// Walk the same inputs twice with LAB_OPT_CHECK: once to allocate, once
// to check the actual machine state as instructions are emitted.
use :: proc(w: ^Writer, id: Id, $check: bool) {
	if remade(w, id) do return
	when check {
		expect(w, id, w.values[id].home)
	} else {
		codegen.use(&w.scan, id)
	}
}

address_inputs :: proc(w: ^Writer, id: Id, $check: bool) {
	a := &w.addresses[w.values[id].at]
	use(w, a.base, check)
	if a.index != NONE do use(w, a.index, check)
}

inputs :: proc(w: ^Writer, step: ^Step, $check: bool) {
	op := operation(w, step.id)
	i := &w.insts[op]
	if i.op == .Select && w.values[i.a].folded {
		use(w, i.b, check)
		use(w, i.c, check)
		op = i.a
		i = &w.insts[op]
	}
	if w.values[op].use_flags do return
	if i.op == .Mul && w.values[op].at != 0 {
		use(w, w.insts[i.a].a, check)
	} else if i.op == .Load || i.op == .Store {
		address_inputs(w, op, check)
		if i.b != NONE && w.addresses[w.values[op].at].change == 0 do use(w, i.b, check)
	} else {
		for ids in opt.takes(w.f, w.values[op].mask != 0 ? &w.insts[i.a] : i) do for id in ids {
			if id == NONE do continue
			if w.insts[id].op == .Load && w.values[id].folded do address_inputs(w, id, check)
			else do use(w, id, check)
		}
	}
}

// The optimizer has a float as a word of bits, so it can travel across
// a call in a saved integer register.
define :: proc(w: ^Writer, id: Id, like := NONE, want: u32 = ABSENT) {
	if id == NONE do return
	op := w.insts[id].op
	fp := vector_reg(want) || (op >= .Fadd && op <= .Fdiv) || op == .From_Int || op == .To_Float
	codegen.define(&w.scan, id, w.registers & (fp ? FLOATING | SAVED : GENERAL), like)
	if want < OUTGOING do w.scan.ranges[id].prefer |= bit(want)
}

define_step :: proc(w: ^Writer, step: ^Step) {
	i := &w.insts[operation(w, step.id)]
	if i.op == .Call || i.op == .Call_Ptr {
		call := opt.get_call(w.f, i)
		p := places(call.sig)
		for arg, k in call.args[:call.sig.count] {
			if arg != NONE && p.at[k] < OUTGOING do w.scan.ranges[arg].prefer |= bit(p.at[k])
		}
		define(w, step.first, NONE, result(call.sig.result))
		define(w, step.second, NONE, result(call.sig.result, true))
	} else {
		like := i.op == .Select ? i.c : i.a
		define(w, step.first, like)
		define(w, step.second, like)
	}
}

// The unusual way through what's inlined of the runtime: a buffer that's full,
// an empty free list, an object with flags.
rare :: proc(w: ^Writer, steps: []Step) -> bool {
	for step in steps {
		i := &w.insts[step.id]
		if i.op != .Call do continue
		switch string(opt.get_call(w.f, i).sig.name) {
		case "sl_mutbytes_reserve", "sl_list_grow", "sl_buf_grow", "sl_alloc_more", "sl_retain_slow", "sl_retain_counted_slow", "sl_release_slow": return true
		}
	}
	return false
}

allocate :: proc(w: ^Writer) {
	scan := &w.scan
	codegen.reset(scan, len(w.insts), len(w.blocks))
	p := places(&w.f.sig, true)
	for b in w.f.order.items {
		block := &w.blocks[b]
		steps := w.steps[w.code[b].begin:w.code[b].end]
		weight := u32(block.cold ? 1 : 4 << (3*min(3, w.shape.depth[b])))
		unusual := rare(w, steps)
		if unusual do weight = max(weight/32, 1)
		codegen.begin(scan, b, weight)
		if b == 0 do for id in w.params do define(w, id, NONE, p.at[w.insts[id].imm])
		for id, k in block.params.items {
			pred := w.shape.preds[w.shape.first[b]]
			define(w, id, w.blocks[pred.from].out[pred.edge].args[k])
		}
		for &step in steps {
			inputs(w, &step, false)
			// Saving values around a call that's always made was slower than
			// keeping them in the stack, where many uses can read them.
			if unusual && step.lost == CALLER_SAVED do step.call = codegen.advance_call(scan, step.lost)
			else do codegen.advance(scan, step.lost)
			define_step(w, &step)
		}
		// Nothing needs scratch between the last operation and a return
		// of its result. Let the operation write rax itself.
		end := opt.end_of(w.f, b)
		if end.op == .Return && end.a != NONE && result(w.f.sig.result) == AX && w.registers & bit(AX) != 0 &&
		   len(steps) >= 2 && steps[len(steps)-2].first == end.a && w.values[end.a].uses == 1 {
			scan.ranges[end.a].allowed = bit(AX)
		}
		for edge in block.out do for arg in edge.args do use(w, arg, false)
		codegen.end(scan)
	}
	codegen.intervals(scan, w.shape.first, w.shape.preds)
	codegen.allocate(scan, w.f.order.items, SAVED)
	// At a loop's end a join can take many values just to give them
	// back to the head. If a value lives in a stack word there, try to
	// take it in that same word here. The slot scan checks for overlap.
	for b in w.f.order.items {
		block := &w.blocks[b]
		back := &block.out[0]
		if len(block.params.items) == 0 || opt.end_of(w.f, b).op != .Jump || w.shape.place[back.to] >= w.shape.place[b] do continue
		for id, k in back.args {
			to := w.blocks[back.to].params.items[k]
			if w.insts[id].op != .Phi || w.insts[id].block != b || w.values[id].uses != 1 || scan.ranges[to].home != ABSENT do continue
			scan.ranges[id].home, scan.ranges[id].like = ABSENT, to
		}
	}
}

homes :: proc(w: ^Writer) -> opt.Problem {
	clear(&w.params)
	for &i, id in w.insts do if i.op == .Param && w.values[id].uses != 0 do append(&w.params, Id(id))
	allocate(w)
	spilled := false
	for id in w.scan.defs {
		place := w.scan.ranges[id].home
		if place != ABSENT do w.saved |= bit(place) & SAVED
		else do spilled = true
		if codegen.saved_around(&w.scan, &w.scan.ranges[id]) do spilled = true
	}
	pushed := intrinsics.count_ones(w.saved)*8
	bytes := u64(pushed)
	if spilled do bytes += 8*u64(codegen.slots(&w.scan, w.f.order.items, LOCAL+pushed/8))
	for id in w.scan.defs do w.values[id].home = w.scan.ranges[id].home
	if w.opts.check {
		codegen.fit(&w.state, int(LOCAL)+int(bytes/8))
		mem.zero_slice(w.state[:])
	}
	// Each Room has an address of its own, distinct from every other
	// room, spilled value and outgoing argument.
	for &i, id in w.insts {
		if i.op != .Room || w.values[id].uses == 0 do continue
		if i.imm < 0 || !fits32(i.imm) do return "frame too large"
		bytes += (u64(i.imm)+7) &~ 7
		if bytes > u64(max(i32)) do return "frame too large"
		w.values[id].at = -i32(bytes)
	}
	if w.calls do bytes = (bytes+8*u64(w.arguments_on_stack)+15) &~ 15
	if bytes > u64(max(i32)) do return "frame too large"
	w.frame = u32(bytes)-pushed
	return nil
}

// Track SSA identities through actual moves and clobbers. Every incoming
// edge has to establish the same state, up to renaming its arguments to
// the block's parameters. Report the first discrepancy to the caller.
expect :: proc(w: ^Writer, id: Id, at: u32) {
	if w.problem != nil do return
	if int(at) >= len(w.state) {
		w.problem = fmt.aprintf("expected value %d at nonexistent place %d", id, at)
	} else if w.state[at] != id {
		w.problem = fmt.aprintf("expected value %d at place %d, found %d", id, at, w.state[at])
	}
}

forget :: proc(w: ^Writer, mask: Mask) {
	for regs := mask; regs != 0; regs &= regs-1 do w.state[intrinsics.count_trailing_zeros(regs)] = NONE
}

claim :: proc(w: ^Writer, id: Id) {
	home := w.values[id].home
	expect(w, NONE, home)
	if w.problem == nil do w.state[home] = id
}

entering :: proc(w: ^Writer, b: Block_Id) {
	mem.zero_slice(w.state[:])
	// A separate slot has one definition and nothing else can overwrite
	// it. Treat it as live outside the block that defines it.
	for id in w.scan.separate do if w.scan.ranges[id].block != b do claim(w, id)
	for p := w.scan.blocks[b].live; p != 0; p = w.scan.live[p].next do claim(w, w.scan.live[p].id)
	for id in w.blocks[b].params.items do claim(w, id)
}

live_through :: proc(w: ^Writer, way: ^opt.Edge) {
	for p := w.scan.blocks[way.to].live; p != 0; p = w.scan.live[p].next {
		id := w.scan.live[p].id
		expect(w, id, w.values[id].home)
	}
}

leaving :: proc(w: ^Writer, way: ^opt.Edge) {
	live_through(w, way)
	params := w.blocks[way.to].params.items
	for id, k in way.args do expect(w, id, w.values[params[k]].home)
}
