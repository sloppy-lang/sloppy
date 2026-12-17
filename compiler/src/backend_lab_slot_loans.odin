package sloppy

import "core:slice"

// A reference load moves the owner out of its private slot. lab_local_read
// normally puts back a retained copy at once. If the snapshot is only lent,
// restore the original at its release instead. Nothing else may access the
// slot in this interval, including a second read of the same local.
lab_lend_slots :: proc(l: ^Lab_Lowering) {
	code := l.fn.code[:]
	reads := l.slot_reads[:]
	clear(&l.slot_reads)
	// Keep frame-limit fallback independent of this pass, even if every
	// exit needed its own cleanup. A defer may also retain its arguments.
	bound := len(code) + len(l.fn.params)
	for e in l.exits {
		bound += 3 + 2*(e.owned[1]-e.owned[0] + e.temps[1]-e.temps[0]) +
		         (LAB_MAX_PARAMS+1)*(e.defers[1]-e.defers[0])
	}
	if bound > LAB_VERIFY_LIMIT do return
	resize(&l.loan_ids, len(code))
	labels := l.loan_ids[:]
	slice.fill(labels, 0)
	for op in code {
		if op.target > 0 && op.target < len(code) do labels[op.target] = -1
	}
	for e, i in l.exits do if labels[e.at] == 0 do labels[e.at] = i+1
	for id in reads {
		if id+3 >= len(code) do break
		slot := code[id].a
		if code[id+1].op != "retain" || code[id+1].a != id ||
		   code[id+2].op != "store" || code[id+2].a != slot || code[id+2].b != id ||
		   labels[id+1] != 0 || labels[id+2] != 0 {
			continue
		}
		guard := -1
		window: for pc := id+3; pc < min(len(code), id+24); pc += 1 {
			if labels[pc] < 0 do break
			op := code[pc]
			switch op.op {
			case "load":
				if op.a == slot do break window
			case "store":
				if op.a == slot || op.b == id do break window
			case "retain":
				if op.a == id do break window
			case "call":
				call := l.fn.calls[op.a]
				for arg, i in call.args do if arg == id && call.takes[i] do break window
			case "guard", "add", "sub", "mul", "byteAt":
				if guard >= 0 || labels[pc] <= 0 do break window
				guard = labels[pc]-1
			case "release":
				if op.a != id do continue
				if guard >= 0 && !lab_lend_exit(l, guard, id, slot) do break window
				code[pc] = code[id+2]
				// Reuse the consumed prefix for the pairs to remove.
				append(&l.slot_reads, id+1)
				break window
			case "const", "literal", "field", "payload", "length", "equal", "contains", "startsWith", "endsWith":
			case:
				break window
			}
		}
	}
}

// The temporary's release was never final. Drop the one owner in the slot's
// original position, after defers, not at the temporary's earlier position.
// Only split short shared tails; copying long tails could dwarf the saving.
lab_lend_exit :: proc(l: ^Lab_Lowering, guard, id, slot: int) -> bool {
	e := &l.exits[guard]
	if e.owned[1]-e.owned[0] > 4 || e.temps[1]-e.temps[0] > 24 do return false
	temp, present := slice.linear_search(l.exit_ids[e.temps[0]:e.temps[1]], id)
	if !present do return false
	owners := l.exit_ids[e.owned[0]:e.owned[1]]
	at, found := slice.linear_search(owners, slot)
	if !found do return false
	l.exit_ids[e.temps[0]+temp] = -1
	start := len(l.exit_ids)
	resize(&l.exit_ids, start+len(owners))
	copy(l.exit_ids[start:], l.exit_ids[e.owned[0]:e.owned[1]])
	e.owned = {start, len(l.exit_ids)}
	l.exit_ids[e.owned[0]+at] = id
	return true
}

// Pack once after cold tails have consumed the original snapshot IDs.
lab_compact_slots :: proc(l: ^Lab_Lowering) {
	code := l.fn.code[:]
	resize(&l.loan_ids, len(code))
	ids := l.loan_ids[:]
	// A successful loan always removes two consecutive operations.
	// Move whole runs, leaving the prefix before the first pair in place.
	first := l.slot_reads[0]
	for i in 0..<first do ids[i] = i
	n, start := first, first
	for gap in l.slot_reads {
		for i in start..<gap do ids[i] = n + (i-start)
		if n != start do copy(code[n:], code[start:gap])
		n += gap-start
		start = gap+2
	}
	for i in start..<len(ids) do ids[i] = n + (i-start)
	n += copy(code[n:], code[start:])
	resize(&l.fn.code, n)
	for &op in l.fn.code {
		if op.a >= first {
			switch op.op {
			case "arg", "literal", "const", "call", "defer_push", "defer_call":
			case:
				op.a = ids[op.a]
			}
		}
		if op.b >= first && op.op != "field" do op.b = ids[op.b]
		if op.target > 0 do op.target = ids[op.target]
	}
	// Different calls may share arguments (e.g. scope wait and cancel).
	// Never rewrite a shared slice twice.
	count := 0
	for call in l.fn.calls do count += len(call.args)
	args := make([]int, count)
	for &call in l.fn.calls {
		for id, i in call.args do args[i] = ids[id]
		call.args, args = args[:len(call.args)], args[len(call.args):]
	}
	for &id in l.literal_ops do id = ids[id]
	for &e in l.exits do e.at = ids[e.at]
}
