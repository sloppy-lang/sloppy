package sloppy

import "core:slice"

// A parameter whose default is `[]` is the empty list whenever no call in the program gives it anything else. The function reads whether it's given from a word of the program's constant data, which is only
// written once every body is lowered and its calls are known (`lab_ir_unasked_settle`), and takes an immortal empty list in its place when
// it isn't. LLVM folds both, the word and the list's length, from the constant data (`fold_constants`), without having to inline anything,
// so what the function does with a list that has something in it isn't in the program: a health route with no checks has nothing that
// runs them. A call that passes on a parameter of its own that's folded, as it is, gives this one only if that one is given, so it holds
// through a function that hands its parameter to another, as `Api.health` hands its checks to `healthHandler`. The native writer reads the
// word at run time, and does what the function always did.
//
// A release also knows which way an `if` like `if level > 4 { ... }` goes that calls C, where `level` is an `int` parameter. It does where each
// call in the program writes out what it gives, or leaves it to a default that's written out, and all of those numbers compare alike. LLVM
// optimizes a program in many parts, each alone, so it doesn't see what a call in another part gives. With this, a program that compresses
// only at low levels has none of the C that only the high ones need. An `if` that calls no C is left alone: folding those too makes LLVM
// inline more, and programs came out larger as often as smaller.

Lab_IR_Unasked :: struct {
	folds:   u64, // the parameters, by their place among those written, that it takes as `[]` when they're not given
	given:   u64, // those a call gives something, or every one if the function is reached other than by a call written out
	called:  bool, // by a call written out, which none of a function that's only reached otherwise is, as a function's value or a table's slot
	numbers: map[int][2]i64, // the least and the greatest number a call writes out for an `int`, by its place, which one that's given can also be
	passed:  [dynamic]Lab_IR_Passed,
}

// A call that gives parameter `index` the parameter `from_index` of the function it's in, which that folds, or which is an `int`, as it is:
// given only if that is.
Lab_IR_Passed :: struct {
	index:      int,
	from:       ^Instance,
	from_index: int,
}

// What a word says of a parameter, by the function and the parameter's place: whether it's given, whether the numbers that calls have for it
// differ in how they compare with `with`, or one of those numbers.
Lab_IR_Unasked_Flag :: struct {
	inst:  ^Instance,
	index: int,
	says:  enum u8 {Given, Differ, Number},
	op:    Binary_Op,
	with:  i64,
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
	if inst == nil || !lab_ir_may_write() do return
	lab_ir_unasked_of(g.ir_only, inst).given = max(u64)
}

// The empty list of type `t`, whose layout is `key`: one immortal object for each type of list, which nothing writes or counts.
lab_ir_empty_list :: proc(l: ^Lab_Lowering, pos: Pos, t: ^Type, key: string) -> (id: int, ok: bool) {
	name := lab_ir_empty_list_object(l, t, key) or_return
	// One reader for each type of list, wherever it's read, as a unit has, and not one for each place.
	call := Lab_Call{instance = aprintf("fn_static_empty_%s", key), result = .Obj, records = slice.clone([]string{key}), immortal = true, no_unwind = true}
	l.globals[call.instance] = name
	return lab_call_at(l, pos, call), true
}

// Its object's name, laid out the first time it's asked for.
@(private = "file")
lab_ir_empty_list_object :: proc(l: ^Lab_Lowering, t: ^Type, key: string) -> (string, bool) {
	g := l.gen
	if !lab_ir_require(g, t) do return "", false
	name := aprintf("lab_empty_list_%s", key)
	if name in g.ir_only.empty_lists do return name, true
	if !lab_ir_may_write() do return "", false
	datum, ok := lab_const_layout(g, {kind = .No_Items, name = name, ct = lab_ir_layout(g, t)})
	if !ok || len(datum.refs) != 1 do return "", false
	// Not its own address: LLVM reads through a constant only if it doesn't name itself.
	datum.refs[0].name = LAB_NO_ITEMS
	lab_log_taint(.Constant)
	g.ir_only.empty_lists[name] = datum
	g.ir_only.const_objects[name] = true
	return name, true
}

// Whether the parameter of `inst` at `index` is one that a release knows the numbers of.
@(private = "file")
lab_ir_unasked_int :: proc(inst: ^Instance, index: int) -> bool {
	at := index + (inst.f.has_self ? 1 : 0)
	return ir_only_release && at < len(inst.params) && types_equal(inst.params[at], t_int)
}

// A call has one of `least` to `greatest` for the parameter at `index`. Returns whether that's news.
@(private = "file")
lab_ir_unasked_number :: proc(u: ^Lab_IR_Unasked, index: int, least, greatest: i64) -> bool {
	said, some := u.numbers[index]
	now := some ? [2]i64{min(said[0], least), max(said[1], greatest)} : [2]i64{least, greatest}
	if some && now == said do return false
	u.numbers[index] = now
	return true
}

// The number that `e` writes out, itself or as the name of a constant.
@(private = "file")
lab_ir_unasked_written :: proc(e: ^Expr) -> (n: i64, ok: bool) {
	if e == nil do return
	if ref, constant := e.res.(Res_Const); constant {
		b := ref.binding
		if b == nil || b.at_start != nil || b.const_value == e || !types_equal(b.type, t_int) do return
		return lab_default_int_expr(b.const_value)
	}
	return lab_default_int_expr(e)
}

@(private = "file")
lab_ir_unasked_holds :: proc(op: Binary_Op, a, b: i64) -> bool {
	#partial switch op {
	case .Lt: return a < b
	case .Le: return a <= b
	case .Gt: return a > b
	case .Ge: return a >= b
	case .Eq: return a == b
	}
	return a != b
}

// Whether an arm of the `if` whose condition is being lowered calls C.
@(private = "file")
lab_ir_unasked_to_c :: proc(l: ^Lab_Lowering) -> bool {
	if l.deciding == nil do return false
	v := l.deciding.v.(If_Expr) or_return
	calls := false
	visit := Tree_Visit{data = &calls, expr = proc(v: ^Tree_Visit, e: ^Expr) {
		if res, call := e.res.(Res_Call); call && res.f != nil && res.f.decl != nil && res.f.decl.is_extern do (^bool)(v.data)^ = true
	}}
	tree_visit_block(&visit, v.then)
	tree_visit_expr(&visit, v.otherwise)
	return calls
}

// What `v` compares, in a release, where it decides whether C is called, and its left side is a parameter and its right a number that's
// written out: not `a`, the parameter, but a number that calls write out for it. It's `a` still where some call gives it another way, or the
// comparison comes out differently for two of the numbers.
lab_ir_unasked_compared :: proc(l: ^Lab_Lowering, v: Binary, a: int, pos: Pos) -> int {
	p := l.gen.ir_only
	if p == nil || !ir_only_release do return a
	with, written := lab_ir_unasked_written(v.right)
	if !written do return a
	inst, at, is_param := lab_ir_unasked_param(v.left)
	if !is_param || !lab_ir_unasked_int(inst, at) || !lab_ir_unasked_to_c(l) || !lab_ir_may_write() do return a
	differ := aprintf("lab_differ_%s_%d_%v_%x", inst.name, at, v.op, transmute(u64)with)
	number := aprintf("lab_number_%s_%d", inst.name, at)
	p.unasked_flags[differ] = {inst, at, .Differ, v.op, with}
	p.unasked_flags[number] = {inst, at, .Number, v.op, 0}
	does := lab_ir_unasked_given(l, pos, differ)
	for_all := lab_ir_unasked_word(l, pos, number)
	local := lab_join_slot(l, .I64)
	otherwise := lab_add(l, {op = .Unless, a = does})
	lab_add(l, {op = .Store, a = local, b = a})
	done := lab_add(l, {op = .Jump})
	l.fn.code[otherwise].target = len(l.fn.code)
	lab_add(l, {op = .Store, a = local, b = for_all})
	l.fn.code[done].target = len(l.fn.code)
	return lab_join_value(l, local, .I64)
}

// At the start of `inst`'s body: each parameter whose default is `[]` that the body asks something of is the empty list when it's not
// given. A parameter it only passes on is noted as folded, for the function it's passed to, and left as it is.
lab_ir_unasked_prologue :: proc(l: ^Lab_Lowering, inst: ^Instance) {
	g := l.gen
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
		g.ir_only.unasked_flags[flag] = {inst = inst, index = i}
	}
}

@(private = "file")
lab_ir_unasked_word :: proc(l: ^Lab_Lowering, pos: Pos, name: string) -> int {
	read := Lab_Call{instance = aprintf("fn_static_%s_%d", gf.fc.name, len(l.fn.calls)), result = .I64, no_unwind = true}
	l.globals[read.instance] = name
	return lab_call_at(l, pos, read)
}

@(private = "file")
lab_ir_unasked_given :: proc(l: ^Lab_Lowering, pos: Pos, flag: string) -> int {
	word := lab_ir_unasked_word(l, pos, flag)
	zero := lab_add(l, {op = .Const, kind = .I64})
	return lab_add(l, {op = .Ne, kind = .Bool, a = word, b = zero})
}

// A call written out to `inst`, which `f` was resolved to with `slots` in its parameters' places: each it leaves to its default isn't given,
// nor is one that's a folded parameter of the function it's in, passed on as it is, unless that one is. An `int` isn't given either where its
// number is written out, in the call or as the default.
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
		default := i < len(f.decl.args) ? f.decl.args[i].default : nil
		number := lab_ir_unasked_int(inst, i)
		if number {
			if n, written := lab_ir_unasked_written(slot != nil ? slot : default); written {
				u = lab_ir_unasked_of(p, inst)
				lab_ir_unasked_number(u, i, n, n)
				continue
			}
		} else if slot == nil || slot == default || lab_ir_empty_literal(slot) {
			continue
		}
		if from, at, ok := lab_ir_unasked_param(slot); ok && i + offset < len(inst.params) && (number || p.unasked[from].folds & (1 << uint(at)) != 0) {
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

// The parameter that `value` is, as it is, of the function being lowered or of the one that the closure being lowered is in: the function and
// its place.
@(private = "file")
lab_ir_unasked_param :: proc(value: ^Expr) -> (from: ^Instance, at: int, ok: bool) {
	from = gf.emitting
	if from != nil && from.name == "" do from = from.asked_by
	if from == nil || value == nil do return
	if _, is_name := value.v.(Ident); !is_name do return
	local, is_local := value.res.(Res_Local)
	if !is_local || local.binding == nil || local.binding.is_var || local.binding.assigned do return
	for b, i in from.f.bindings do if b == local.binding && i < 64 do return from, i, true
	return
}

// Once every body is lowered and every helper built: which folded parameters are given, as a word for each, and the empty lists, as
// constant data. A parameter passed on from one that's given is given too, and may be any number that one may be.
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
				if known && from.given & (1 << uint(passed.from_index)) == 0 {
					if n, some := from.numbers[passed.from_index]; some do changed |= lab_ir_unasked_number(&u, passed.index, n[0], n[1])
					continue
				}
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
		u, known := p.unasked[flag.inst]
		given := !known || u.given & (1 << uint(flag.index)) != 0
		numbers, some := u.numbers[flag.index]
		switch flag.says {
		case .Given:
			datum.bytes[0] = given ? 1 : 0
		case .Differ:
			between := (flag.op == .Eq || flag.op == .Ne) && numbers[0] < flag.with && flag.with < numbers[1]
			differ := between || lab_ir_unasked_holds(flag.op, numbers[0], flag.with) != lab_ir_unasked_holds(flag.op, numbers[1], flag.with)
			datum.bytes[0] = given || !some || differ ? 1 : 0
		case .Number:
			(^i64le)(raw_data(datum.bytes))^ = i64le(numbers[0])
		}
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
