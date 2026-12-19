package sloppy

lab_verify_checked :: proc(op: Lab_Opcode) -> bool {
	return op == .Add || op == .Sub || op == .Mul
}

lab_verify_op :: proc(v: ^Lab_Verifier) -> string {
	f, pc, state := v.fn, v.pc, &v.state
	code := f.code[:]
	ins := &code[pc]
	op, kind, a, b, target := ins.op, ins.kind, ins.a, ins.b, ins.target
	// A live mutable reference must be moved out before it can be dropped.
	drain := op == .Load && lab_reference(kind) && pc+1 < len(code) && code[pc+1].op == .Release && code[pc+1].a == pc
	if state.failed && !drain && op != .Panic && op != .Retain && op != .Release && op != .Defer_Call && op != .Unwind && op != .Jump {
		return "invalid cleanup"
	}
	if state.pending && op != .Guard && op != .Retain && op != .Defer_Call && op != .Payload do return "missing unwind guard"
	if target != 0 && !lab_verify_checked(op) && op != .When && op != .Unless && op != .Guard && op != .Byte_At && op != .Jump {
		return "unexpected successor"
	}
	result: Lab_Kind
	#partial switch op {
	case .Arg:
		if uint(a) >= uint(len(f.params)) || v.loaded[a] != 0 && v.loaded[a] != pc + 1 do return "invalid argument"
		v.loaded[a] = pc + 1
		result = f.params[a]
		if result == .Obj do v.layouts[pc] = f.records[a + 1]
		if f.takes[a] {
			if pc != a do return "owned arguments must be bound at entry"
			state.owned[pc] = 1
		} else if lab_reference(result) {
			v.borrowed[pc] = true
		}
	case .Literal:
		if uint(a) >= uint(v.data_count) do return "invalid literal reference"
		result = .Str
		if record := v.data[a].record; record != "" {
			result = .Obj
			v.layouts[pc] = record
		}
		v.borrowed[pc] = true
		v.immortal[pc] = true
	case .Field:
		if uint(b) >= uint(len(f.fields)) do return "bad field index"
		field := &f.fields[b]
		if err := lab_verify_use(v, a, .Obj, field.owner); err != "" do return err
		result = field.result
		if result == .Obj do v.layouts[pc] = field.record
		if lab_reference(result) {
			if field.mutable {
				if pc + 1 >= len(code) || code[pc + 1].op != .Retain || code[pc + 1].a != pc {
					return "mutable field must be retained immediately"
				}
			} else {
				v.borrowed[pc] = true
			}
		}
	case .Const:
		if kind != .I64 && kind != .Bool do return "bad constant"
		if kind == .Bool && ins.value != 0 && ins.value != 1 do return "bad boolean"
		result = kind
	case .Slot:
		if err := lab_verify_use(v, a, .I64); err != "" do return err
		result = .Slot
		if kind == .Str_Slot || kind == .Obj_Slot {
			if code[a].op != .Const || code[a].value != 0 || state.owned[pc] != 0 do return "invalid empty reference slot"
			result = kind
		}
	case .Load, .Store:
		if uint(a) >= uint(len(code)) || !lab_live(state, a) || code[a].op != .Slot do return "expected live slot"
		cell := code[a].kind
		item := cell == .Str_Slot ? Lab_Kind.Str : cell == .Obj_Slot ? Lab_Kind.Obj : Lab_Kind.I64
		if op == .Store {
			if err := lab_verify_use(v, b, item, v.layouts[a]); err != "" do return err
			if lab_reference(item) {
				if state.owned[a] != 0 do return "overwrite of owned slot"
				if err := lab_verify_consume(v, b); err != "" do return err
				// All incoming edges must agree on the concrete layout.
				if item == .Obj do v.layouts[a] = v.layouts[b]
				state.owned[a] = 1
			}
		} else {
			result = item
			if lab_reference(item) {
				if state.owned[a] != 1 do return "empty reference slot"
				state.owned[a], state.owned[pc] = 0, 1
				if item == .Obj do v.layouts[pc] = v.layouts[a]
			}
		}
	case .Loop:
	case .Jump:
		if kind != .Void do return "jump defines a value"
		// Cleanup may join another cleanup tail, never resume or loop.
		return lab_verify_edge(v, target, state.failed, jump = !state.failed)
	case .Byte_At:
		if err := lab_verify_use(v, a, .Str); err != "" do return err
		if err := lab_verify_use(v, b, .I64); err != "" do return err
		if ins.line <= 0 || f.file == "" do return "bad byteAt location"
		if err := lab_verify_edge(v, target, true); err != "" do return err
		if code[target].op == .Panic do return "byteAt already raised a panic"
		result = .I64
	case .Add, .Sub, .Mul, .Div, .Rem, .Lt, .Le, .Gt, .Ge, .Eq, .Ne:
		if err := lab_verify_use(v, a, .I64); err != "" do return err
		if err := lab_verify_use(v, b, .I64); err != "" do return err
		result = .Bool
		if op == .Div || op == .Rem {
			if ins.line <= 0 || f.file == "" do return "bad division location"
			if v.tasks && (pc + 1 >= len(code) || code[pc + 1].op != .Guard) do return "missing unwind guard"
			state.pending = v.tasks
			result = .I64
		} else if lab_verify_checked(op) {
			result = .I64
			if err := lab_verify_edge(v, target, true); err != "" do return err
			if code[target].op != .Panic || code[target].a != pc do return "wrong overflow edge"
		}
	case .When, .Unless:
		if err := lab_verify_use(v, a, .Bool); err != "" do return err
		if err := lab_verify_edge(v, target, false); err != "" do return err
	case .Guard:
		if !state.pending do return "unexpected unwind guard"
		state.pending = false
		if err := lab_verify_edge(v, target, true); err != "" do return err
	case .Defer_Push:
		if uint(a) >= uint(len(f.calls)) || !f.calls[a].deferred do return "bad defer site"
		for d := state.defers; d != nil; d = d.prev do if d.site == a do return "duplicate defer"
		// A second visit to this PC must have the same incoming defer stack.
		v.pushes[pc] = {a, state.defers}
		state.defers = &v.pushes[pc]
	case .Call, .Defer_Call:
		if uint(a) >= uint(len(f.calls)) do return "bad call site"
		call := &f.calls[a]
		if call.deferred != (op == .Defer_Call) do return "wrong call mode"
		next := pc + 1
		result = call.result
		if result == .Optional {
			if next >= len(code) || code[next].op != .Payload do return "missing call payload"
			result = .I64
			next += 1
		}
		if call.deferred {
			if state.defers == nil || state.defers.site != a do return "wrong defer order"
			state.defers = state.defers.prev
		} else if v.tasks && (next >= len(code) || code[next].op != .Guard) && !lab_cannot_unwind(call.instance) {
			return "missing unwind guard"
		}
		if err := lab_verify_args(v, call); err != "" do return err
		if result == .Obj do v.layouts[pc] = call.records[0]
		if lab_reference(result) && call.immortal {
			if result != .Obj || call.deferred do return "bad immortal result"
			v.borrowed[pc], v.immortal[pc] = true, true
		} else if lab_reference(result) && call.lent {
			// Its first argument's, which holds it; any other is a word, as a position.
			if call.deferred || len(call.args) < 1 || call.takes[0] do return "bad lent result"
			for p, i in call.params[1:] do if lab_reference(p) || call.takes[i + 1] do return "bad lent result"
			v.borrowed[pc] = true
		} else if lab_reference(result) {
			state.owned[pc] = 1
		}
		state.pending = v.tasks && !state.failed && (call.deferred || !lab_cannot_unwind(call.instance))
	case .Payload:
		if pc == 0 || a != pc - 1 || code[a].op != .Call || f.calls[code[a].a].result != .Optional {
			return "invalid call payload"
		}
		result = .I64
	case .Panic:
		if !state.failed || a < 0 || a >= pc || !lab_verify_checked(code[a].op) || ins.line <= 0 || f.file == "" ||
		   code[a].target != pc || ins.line != code[a].line {
			return "wrong panic location"
		}
	case .Retain, .Release:
		if uint(a) >= uint(len(code)) || !lab_live(state, a) || !lab_reference(code[a].kind) do return "expected reference"
		if err := lab_verify_use(v, a, code[a].kind); err != "" do return err
		if op == .Retain {
			state.owned[a] += 1
		} else if err := lab_verify_consume(v, a); err != "" {
			return err
		}
	case .Length:
		if err := lab_verify_use(v, a, .Str); err != "" do return err
		result = .I64
	case .Equal, .Contains, .Starts_With, .Ends_With:
		if err := lab_verify_use(v, a, .Str); err != "" do return err
		if err := lab_verify_use(v, b, .Str); err != "" do return err
		result = .Bool
	case .Return, .Some, .None, .Unwind:
		if kind != .Void || state.failed != (op == .Unwind) do return "wrong exit"
		if op == .Return {
			if err := lab_verify_use(v, a, f.result, lab_verify_key(f.records, 0)); err != "" do return err
			if lab_reference(f.result) {
				if err := lab_verify_consume(v, a); err != "" do return err
			}
		} else if op == .Some || op == .None {
			if f.result != .Optional do return "wrong optional result"
			if op == .Some {
				if err := lab_verify_use(v, a, .I64); err != "" do return err
			}
		}
		remaining: u16
		for count in state.owned do remaining |= count
		if remaining != 0 do return "unreleased references"
		if state.defers != nil do return "skipped defer"
		return ""
	case:
		return tprintf("unknown operation %s", lab_op_names[op])
	}
	if kind != result do return tprintf("wrong result kind for %s", lab_op_names[op])
	if kind != .Void do state.available[pc/64] |= u64(1) << uint(pc%64)
	return lab_verify_edge(v, pc + 1, state.failed)
}

lab_verify_args :: proc(v: ^Lab_Verifier, call: ^Lab_Call) -> string {
	for id, i in call.args {
		if err := lab_verify_use(v, id, call.params[i], lab_verify_key(call.records, i + 1)); err != "" do return err
	}
	for id, i in call.args {
		if call.takes[i] {
			if err := lab_verify_consume(v, id); err != "" do return err
		}
	}
	// The callee can drop every transferred reference before using a borrow.
	for id, i in call.args {
		if !call.takes[i] && lab_reference(call.params[i]) {
			if err := lab_verify_use(v, id, call.params[i]); err != "" do return err
		}
	}
	return ""
}
