package sloppy

lab_verify_checked :: proc(op: string) -> bool {
	return op == "add" || op == "sub" || op == "mul"
}

lab_verify_op :: proc(v: ^Lab_Verifier) -> string {
	f, pc, state := v.fn, v.pc, &v.state
	code := f.code[:]
	ins := &code[pc]
	op, kind, a, b, target := ins.op, ins.kind, ins.a, ins.b, ins.target
	// A live mutable reference must be moved out before it can be dropped.
	drain := op == "load" && lab_reference(kind) && pc+1 < len(code) && code[pc+1].op == "release" && code[pc+1].a == pc
	if state.failed && !drain && op != "panic" && op != "retain" && op != "release" && op != "defer_call" && op != "unwind" && op != "jump" {
		return "invalid cleanup"
	}
	if state.pending && op != "guard" && op != "retain" && op != "defer_call" && op != "payload" do return "missing unwind guard"
	if target != 0 && !lab_verify_checked(op) && op != "when" && op != "unless" && op != "guard" && op != "byteAt" && op != "jump" {
		return "unexpected successor"
	}
	result := ""
	switch op {
	case "arg":
		if uint(a) >= uint(len(f.params)) || v.loaded[a] != 0 && v.loaded[a] != pc + 1 do return "invalid argument"
		v.loaded[a] = pc + 1
		result = f.params[a]
		if result == "obj" do v.layouts[pc] = f.records[a + 1]
		if f.takes[a] {
			if pc != a do return "owned arguments must be bound at entry"
			state.owned[pc] = 1
		} else if lab_reference(result) {
			v.borrowed[pc] = true
		}
	case "literal":
		if uint(a) >= uint(v.data_count) do return "invalid literal reference"
		result = "str"
		if record := v.data[a].record; record != "" {
			result = "obj"
			v.layouts[pc] = record
		}
		v.borrowed[pc] = true
		v.immortal[pc] = true
	case "field":
		if uint(b) >= uint(len(f.fields)) do return "bad field index"
		field := &f.fields[b]
		if err := lab_verify_use(v, a, "obj", field.owner); err != "" do return err
		result = field.result
		if result == "obj" do v.layouts[pc] = field.record
		if lab_reference(result) {
			if field.mutable {
				if pc + 1 >= len(code) || code[pc + 1].op != "retain" || code[pc + 1].a != pc {
					return "mutable field must be retained immediately"
				}
			} else {
				v.borrowed[pc] = true
			}
		}
	case "const":
		if kind != "i64" && kind != "bool" do return "bad constant"
		if kind == "bool" && ins.value != 0 && ins.value != 1 do return "bad boolean"
		result = kind
	case "slot":
		if err := lab_verify_use(v, a, "i64"); err != "" do return err
		result = "slot"
		if kind == "str_slot" || kind == "obj_slot" {
			if code[a].op != "const" || code[a].value != 0 || state.owned[pc] != 0 do return "invalid empty reference slot"
			result = kind
		}
	case "load", "store":
		if uint(a) >= uint(len(code)) || !lab_live(state, a) || code[a].op != "slot" do return "expected live slot"
		cell := code[a].kind
		item := cell == "str_slot" ? "str" : cell == "obj_slot" ? "obj" : "i64"
		if op == "store" {
			if err := lab_verify_use(v, b, item, v.layouts[a]); err != "" do return err
			if lab_reference(item) {
				if state.owned[a] != 0 do return "overwrite of owned slot"
				if err := lab_verify_consume(v, b); err != "" do return err
				// All incoming edges must agree on the concrete layout.
				if item == "obj" do v.layouts[a] = v.layouts[b]
				state.owned[a] = 1
			}
		} else {
			result = item
			if lab_reference(item) {
				if state.owned[a] != 1 do return "empty reference slot"
				state.owned[a], state.owned[pc] = 0, 1
				if item == "obj" do v.layouts[pc] = v.layouts[a]
			}
		}
	case "loop":
	case "jump":
		if kind != "" do return "jump defines a value"
		// Cleanup may join another cleanup tail, never resume or loop.
		return lab_verify_edge(v, target, state.failed, jump = !state.failed)
	case "byteAt":
		if err := lab_verify_use(v, a, "str"); err != "" do return err
		if err := lab_verify_use(v, b, "i64"); err != "" do return err
		if ins.line <= 0 || f.file == "" do return "bad byteAt location"
		if err := lab_verify_edge(v, target, true); err != "" do return err
		if code[target].op == "panic" do return "byteAt already raised a panic"
		result = "i64"
	case "add", "sub", "mul", "div", "rem", "lt", "le", "gt", "ge", "eq", "ne":
		if err := lab_verify_use(v, a, "i64"); err != "" do return err
		if err := lab_verify_use(v, b, "i64"); err != "" do return err
		result = "bool"
		if op == "div" || op == "rem" {
			if ins.line <= 0 || f.file == "" do return "bad division location"
			if v.tasks && (pc + 1 >= len(code) || code[pc + 1].op != "guard") do return "missing unwind guard"
			state.pending = v.tasks
			result = "i64"
		} else if lab_verify_checked(op) {
			result = "i64"
			if err := lab_verify_edge(v, target, true); err != "" do return err
			if code[target].op != "panic" || code[target].a != pc do return "wrong overflow edge"
		}
	case "when", "unless":
		if err := lab_verify_use(v, a, "bool"); err != "" do return err
		if err := lab_verify_edge(v, target, false); err != "" do return err
	case "guard":
		if !state.pending do return "unexpected unwind guard"
		state.pending = false
		if err := lab_verify_edge(v, target, true); err != "" do return err
	case "defer_push":
		if uint(a) >= uint(len(f.calls)) || !f.calls[a].deferred do return "bad defer site"
		for d := state.defers; d != nil; d = d.prev do if d.site == a do return "duplicate defer"
		// A second visit to this PC must have the same incoming defer stack.
		v.pushes[pc] = {a, state.defers}
		state.defers = &v.pushes[pc]
	case "call", "defer_call":
		if uint(a) >= uint(len(f.calls)) do return "bad call site"
		call := &f.calls[a]
		if call.deferred != (op == "defer_call") do return "wrong call mode"
		next := pc + 1
		result = call.result
		if result == "optional" {
			if next >= len(code) || code[next].op != "payload" do return "missing call payload"
			result = "i64"
			next += 1
		}
		if call.deferred {
			if state.defers == nil || state.defers.site != a do return "wrong defer order"
			state.defers = state.defers.prev
		} else if v.tasks && (next >= len(code) || code[next].op != "guard") {
			return "missing unwind guard"
		}
		if err := lab_verify_args(v, call); err != "" do return err
		if result == "obj" do v.layouts[pc] = call.records[0]
		if lab_reference(result) && call.immortal {
			if result != "obj" || call.deferred do return "bad immortal result"
			v.borrowed[pc], v.immortal[pc] = true, true
		} else if lab_reference(result) && call.lent {
			if result != "obj" || call.deferred || len(call.args) != 1 || call.takes[0] do return "bad lent result"
			v.borrowed[pc] = true
		} else if lab_reference(result) {
			state.owned[pc] = 1
		}
		state.pending = v.tasks && !state.failed
	case "payload":
		if pc == 0 || a != pc - 1 || code[a].op != "call" || f.calls[code[a].a].result != "optional" {
			return "invalid call payload"
		}
		result = "i64"
	case "panic":
		if !state.failed || a < 0 || a >= pc || !lab_verify_checked(code[a].op) || ins.line <= 0 || f.file == "" ||
		   code[a].target != pc || ins.line != code[a].line {
			return "wrong panic location"
		}
	case "retain", "release":
		if uint(a) >= uint(len(code)) || !lab_live(state, a) || !lab_reference(code[a].kind) do return "expected reference"
		if err := lab_verify_use(v, a, code[a].kind); err != "" do return err
		if op == "retain" {
			state.owned[a] += 1
		} else if err := lab_verify_consume(v, a); err != "" {
			return err
		}
	case "length":
		if err := lab_verify_use(v, a, "str"); err != "" do return err
		result = "i64"
	case "equal", "contains", "startsWith", "endsWith":
		if err := lab_verify_use(v, a, "str"); err != "" do return err
		if err := lab_verify_use(v, b, "str"); err != "" do return err
		result = "bool"
	case "return", "some", "none", "unwind":
		if kind != "" || state.failed != (op == "unwind") do return "wrong exit"
		if op == "return" {
			if err := lab_verify_use(v, a, f.result, lab_verify_key(f.records, 0)); err != "" do return err
			if lab_reference(f.result) {
				if err := lab_verify_consume(v, a); err != "" do return err
			}
		} else if op == "some" || op == "none" {
			if f.result != "optional" do return "wrong optional result"
			if op == "some" {
				if err := lab_verify_use(v, a, "i64"); err != "" do return err
			}
		}
		remaining: u16
		for count in state.owned do remaining |= count
		if remaining != 0 do return "unreleased references"
		if state.defers != nil do return "skipped defer"
		return ""
	case:
		return tprintf("unknown operation %s", op)
	}
	if kind != result do return tprintf("wrong result kind for %s", op)
	if kind != "" do state.available[pc/64] |= u64(1) << uint(pc%64)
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
