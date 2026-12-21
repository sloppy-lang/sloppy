package sloppy

import "core:slice"

// A parameter whose default is `[]`, in a strict build, is the empty list whenever no call in the program gives it anything else, as the C
// path's `emit_unasked` tells the C compiler. The function reads whether it's given from a word of the program's constant data, which is only
// written once every body is lowered and its calls are known (`lab_ir_unasked_settle`), and takes an immortal empty list in its place when
// it isn't. LLVM folds both, the word and the list's length, from the constant data (`fold_constants`), without having to inline anything,
// so what the function does with a list that has something in it isn't in the program: a health route with no checks has nothing that
// runs them. A call that passes on a parameter of its own that's folded, as it is, gives this one only if that one is given, so it holds
// through a function that hands its parameter to another, as `Api.health` hands its checks to `healthHandler`. The native writer reads the
// word at run time, and does what the function always did.

Lab_IR_Unasked :: struct {
	folds:  u64, // the parameters, by their place among those written, that it takes as `[]` when they're not given
	given:  u64, // those a call gives something, or every one if the function is reached other than by a call written out
	called: bool, // by a call written out, which none of a function that's only reached otherwise is, as a function's value or a table's slot
	passed: [dynamic]Lab_IR_Passed,
}

// A call that gives parameter `index` the parameter `from_index` of the function it's in, which that folds, as it is: given only if that is.
Lab_IR_Passed :: struct {
	index:      int,
	from:       ^Instance,
	from_index: int,
}

// Where a folded parameter reads whether it's given: the function and the parameter's place.
Lab_IR_Unasked_Flag :: struct {
	inst:  ^Instance,
	index: int,
}

// What an empty list's items are: nothing to read, at an address no list's items are at.
LAB_NO_ITEMS :: "lab_empty_list_items"

@(private = "file")
lab_ir_unasked_of :: proc(p: ^Lab_IR_Program, inst: ^Instance) -> ^Lab_IR_Unasked {
	if inst not_in p.unasked do p.unasked[inst] = {}
	return &p.unasked[inst]
}

// `inst` is reached other than by a call written out, as a function's value, an interface's table or a helper: anything may be given.
lab_ir_unasked_any :: proc(inst: ^Instance) {
	if g.ir_only == nil || inst == nil || !lab_ir_may_write() do return
	lab_ir_unasked_of(g.ir_only, inst).given = max(u64)
}

// The empty list of type `t`, whose layout is `key`: one immortal object for each type of list, which nothing writes or counts.
lab_ir_empty_list :: proc(l: ^Lab_Lowering, pos: Pos, t: ^Type, key: string) -> (id: int, ok: bool) {
	name := lab_ir_empty_list_object(l, t, key) or_return
	// One reader for each type of list, wherever it's read, as a unit has, and not one for each place.
	call := Lab_Call{instance = aprintf("fn_static_empty_%s", key), result = .Obj, records = slice.clone([]string{key}), immortal = true}
	l.globals[call.instance] = name
	return lab_call_at(l, pos, call), true
}

// Its object's name, laid out the first time it's asked for.
@(private = "file")
lab_ir_empty_list_object :: proc(l: ^Lab_Lowering, t: ^Type, key: string) -> (string, bool) {
	g := l.gen
	if g.ir_only == nil || l.early || !lab_ir_require(g, t) do return "", false
	name := aprintf("lab_empty_list_%s", key)
	if name in g.ir_only.empty_lists do return name, true
	if !lab_ir_may_write() do return "", false
	datum, ok := lab_const_layout(g, {kind = .No_Items, name = name, ct = lab_ir_layout(g, t)})
	if !ok || len(datum.refs) != 1 do return "", false
	// Not its own address, as the C path's is: LLVM reads through a constant only if it doesn't name itself.
	datum.refs[0].name = LAB_NO_ITEMS
	g.ir_only.empty_lists[name] = datum
	g.ir_only.const_objects[name] = true
	return name, true
}

// At the start of `inst`'s body: each parameter whose default is `[]` that the body asks something of is the empty list when it's not
// given. A parameter it only passes on is noted as folded, for the function it's passed to, and left as it is.
lab_ir_unasked_prologue :: proc(l: ^Lab_Lowering, inst: ^Instance) {
	g := l.gen
	if g.ir_only == nil || l.early do return
	f := inst.f
	if f.decl == nil || f.decl.body == nil do return
	offset := f.has_self ? 1 : 0
	asked, walked := u64(0), false
	for arg, i in f.decl.args {
		// One with no default is given by every call, and folded only if each passes on one that's folded, or writes `[]` itself.
		if i >= 64 || i >= len(f.bindings) || i + offset >= len(inst.params) || arg.default != nil && !lab_ir_empty_literal(arg.default) do continue
		t := inst.params[i + offset]
		held := canon(t)
		if held == nil || held.kind != .Named || held.info != list_info do continue
		b := f.bindings[i]
		if b == nil || b.boxed || b.is_var || b.assigned do continue
		id, found := l.locals[b]
		if !found do continue
		// The call that reached it is lowered by now. Where one has given it a list already, or it's reached other than by a call written
		// out, it's given, and what the function does with it is left as it is: a function that takes a list with no default is only
		// folded where each call so far passes on one that's folded or writes `[]`.
		bit := u64(1) << uint(i)
		if known, seen := g.ir_only.unasked[inst]; !seen || !known.called || known.given & bit != 0 do continue
		if !walked {
			walk := Asks_Walk{of = f.bindings[:]}
			asks_block(&walk, f.decl.body)
			asked, walked = walk.asked, true
			delete(walk.handed)
		}
		if asked & bit == 0 {
			lab_ir_unasked_of(g.ir_only, inst).folds |= bit
			continue
		}
		key, keyed := lab_list_key(t)
		if !keyed do continue
		op := l.fn.code[id]
		slot := op.op == .Slot && op.kind == .Obj_Slot
		if !slot && !(op.op == .Arg && op.kind == .Obj) do continue
		flag := aprintf("lab_given_%s_%d", inst.name, i)
		// The empty list and the word are read first, as a call can unwind, and every way out of the branch has to hold the same.
		empty := lab_ir_empty_list(l, f.decl.pos, t, key) or_continue
		given := lab_ir_unasked_given(l, f.decl.pos, flag)
		if slot {
			// An owned parameter that's moved from its slot: let go of what the call made, and hold the empty list there instead.
			skip := lab_add(l, {op = .When, a = given})
			old := lab_add(l, {op = .Load, kind = .Obj, a = id})
			lab_add(l, {op = .Release, a = old})
			lab_add(l, {op = .Store, a = id, b = empty})
			l.fn.code[skip].target = len(l.fn.code)
		} else {
			// The parameter stays the function's to release, if it's given it, and what it's read as is a local of its own: the parameter
			// when it's given, and the empty list when it isn't.
			local := lab_join_slot(l, .Obj)
			otherwise := lab_add(l, {op = .Unless, a = given})
			lab_add(l, {op = .Retain, a = id})
			lab_add(l, {op = .Store, a = local, b = id})
			done := lab_add(l, {op = .Jump})
			l.fn.code[otherwise].target = len(l.fn.code)
			lab_add(l, {op = .Store, a = local, b = empty})
			l.fn.code[done].target = len(l.fn.code)
			value := lab_join_value(l, local, .Obj)
			lab_hold_local(l, value)
			l.locals[b] = value
		}
		lab_ir_unasked_of(g.ir_only, inst).folds |= bit
		g.ir_only.unasked_flags[flag] = {inst, i}
	}
}

@(private = "file")
lab_ir_unasked_given :: proc(l: ^Lab_Lowering, pos: Pos, flag: string) -> int {
	read := Lab_Call{instance = aprintf("fn_static_%s_%d", gf.fc.name, len(l.fn.calls)), result = .I64}
	l.globals[read.instance] = flag
	word := lab_call_at(l, pos, read)
	zero := lab_add(l, {op = .Const, kind = .I64})
	return lab_add(l, {op = .Ne, kind = .Bool, a = word, b = zero})
}

// A call written out to `inst`, which `f` was resolved to with `slots` in its parameters' places: each it leaves to its default isn't given,
// nor is one that's a folded parameter of the function it's in, passed on as it is, unless that one is.
lab_ir_unasked_call :: proc(inst: ^Instance, f: ^Fn_Info, slots: []^Expr) {
	p := g.ir_only
	if p == nil || inst == nil || !lab_ir_may_write() do return
	u := lab_ir_unasked_of(p, inst)
	if inst.f != f || f.decl == nil || len(slots) > 64 {
		u.given = max(u64)
		return
	}
	u.called = true
	offset := f.has_self ? 1 : 0
	for slot, i in slots {
		if slot == nil || i < len(f.decl.args) && slot == f.decl.args[i].default || lab_ir_empty_literal(slot) do continue
		if from, at, ok := lab_ir_unasked_param(p, slot); ok && i + offset < len(inst.params) {
			from_offset := from.f.has_self ? 1 : 0
			if at + from_offset < len(from.params) && types_equal(from.params[at + from_offset], inst.params[i + offset]) {
				// Each instance is lowered once, from the main thread, so this is only added to, and an instance is never there twice.
				u = lab_ir_unasked_of(p, inst)
				append(&u.passed, Lab_IR_Passed{index = i, from = from, from_index = at})
				continue
			}
		}
		u = lab_ir_unasked_of(p, inst)
		u.given |= 1 << uint(i)
	}
}

// The parameter of the function being lowered that `value` is, as it is, if that's one it folds: the function and its place.
@(private = "file")
lab_ir_unasked_param :: proc(p: ^Lab_IR_Program, value: ^Expr) -> (from: ^Instance, at: int, ok: bool) {
	from = gf.emitting
	if from == nil || value == nil do return
	if _, is_name := value.v.(Ident); !is_name do return
	local, is_local := value.res.(Res_Local)
	if !is_local || local.binding == nil || local.binding.is_var || local.binding.assigned do return
	u, known := p.unasked[from]
	if !known || u.folds == 0 do return
	for b, i in from.f.bindings {
		if b == local.binding && i < 64 && u.folds & (1 << uint(i)) != 0 do return from, i, true
	}
	return
}

// Once every body is lowered and every helper built: which folded parameters are given, as a word for each, and the empty lists, as
// constant data. A parameter passed on from one that's given is given too.
lab_ir_unasked_settle :: proc(p: ^Lab_IR_Program) {
	if p.unasked_settled do return
	p.unasked_settled = true
	for inst, &u in p.unasked do if inst.given == max(u64) || !u.called do u.given = max(u64)
	for changed := true; changed; {
		changed = false
		for _, &u in p.unasked {
			for passed in u.passed {
				bit := u64(1) << uint(passed.index)
				if u.given & bit != 0 do continue
				from, known := p.unasked[passed.from]
				if known && from.given & (1 << uint(passed.from_index)) == 0 do continue
				u.given |= bit
				changed = true
			}
		}
	}
	flags := make([dynamic]string, 0, len(p.unasked_flags), context.temp_allocator)
	for name in p.unasked_flags do append(&flags, name)
	slice.sort(flags[:])
	for name in flags {
		flag := p.unasked_flags[name]
		datum := Lab_Datum{name = name, bytes = make([]u8, 8), fixed = true}
		if u, known := p.unasked[flag.inst]; !known || u.given & (1 << uint(flag.index)) != 0 do datum.bytes[0] = 1
		append(&p.const_data, datum)
	}
	if len(p.empty_lists) == 0 do return
	lists := make([dynamic]string, 0, len(p.empty_lists), context.temp_allocator)
	for name in p.empty_lists do append(&lists, name)
	slice.sort(lists[:])
	for name in lists do append(&p.const_data, p.empty_lists[name])
	append(&p.const_data, Lab_Datum{name = LAB_NO_ITEMS, bytes = make([]u8, 16), fixed = true})
}

// `[]` written out, which is the same empty list whoever writes it.
@(private = "file")
lab_ir_empty_literal :: proc(e: ^Expr) -> bool {
	list, is_list := e.v.(List_Lit)
	if !is_list || len(list.items) != 0 do return false
	t := canon(e.type)
	return t != nil && t.kind == .Named && t.info == list_info
}
