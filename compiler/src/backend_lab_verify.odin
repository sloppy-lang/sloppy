package sloppy

import "core:slice"
import "core:strings"
import "core:unicode/utf8"

LAB_PARTS :: 4

// Verify the complete module after its calls are resolved.
// This checks the compiler's in-memory IR, before a writer changes its shape.
// `cuts` are where to divide the functions between threads, in order.
lab_verify :: proc(module: Lab_Module, cuts: ..int) -> string {
	return lab_verify_module(module, false, cuts)
}

// With `bodies_clean`, every body has been verified with nothing wrong already, by lab_verify_early_start.
lab_verify_module :: proc(module: Lab_Module, bodies_clean: bool, cuts: []int) -> string {
	if module.version != 2 do return "expected backend IR v2"
	if err := lab_verify_literals(module.data, 0); err != "" do return err

	// Functions and calls stay in place until verification is complete.
	// Keep references instead of duplicating every slice in both tables.
	definitions := make(map[string]^Lab_Function, len(module.functions))
	defer delete(definitions)
	assert(len(cuts) < LAB_PARTS)
	workspace, live_words: [LAB_PARTS]int
	side := 0
	for &f, i in module.functions {
		if len(f.code) == 0 || len(f.code) + len(f.params) > LAB_VERIFY_LIMIT do return aprintf("%s: bad frame size", f.name)
		// The packed plugin view uses NUL-terminated source locations.
		if strings.index_byte(f.file, 0) >= 0 do return aprintf("%s: bad source file", f.name)
		// Only the entry and branch targets need a saved incoming state.
		// A fallthrough with no other predecessor uses the scratch row.
		// Bodies verified already need no workspace, and reading every
		// instruction again for it is most of this loop's time.
		if !bodies_clean {
			rows := 2
			for &op in f.code do if op.target != 0 do rows += 1
			rows = min(rows, len(f.code)+1)
			for side < len(cuts) && i >= cuts[side] do side += 1
			workspace[side] = max(workspace[side], len(f.code) * rows)
			live_words[side] = max(live_words[side], lab_live_words(len(f.code)) * rows)
		}
		if !lab_verify_name(f.name, "lab_fn_") || f.name in definitions do return aprintf("bad or duplicate function %s", f.name)
		sig := Lab_Verify_Signature{f.result, f.params[:], f.takes[:], f.records}
		if err := lab_verify_signature(sig); err != "" do return aprintf("%s: %s", f.name, err)
		definitions[f.name] = &f
	}

	// Body verification indexes the call and getter tables. Check those
	// in source order first. A bad table takes precedence over its own
	// body, but not over a bad instruction in an earlier function.
	end, first := len(module.functions), ""
	agreed := false
	when LAB_HOST do agreed = len(cuts) > 0 && lab_verify_tables_parts(module.functions, definitions, cuts)
	if !agreed do end, first = lab_verify_tables(module.functions, definitions)
	if bodies_clean do return first
	module := module
	module.functions = module.functions[:end]
	when LAB_HOST {
		// Never repeat a large frame's quadratic scratch allocation. Bound
		// the additional ownership workspace to about eight MiB.
		total, most := 0, 0
		for n in workspace do total, most = total + n, max(most, n)
		if len(cuts) > 0 && first == "" && total - most <= 4_000_000 {
			return lab_verify_parts(module, cuts, workspace, live_words)
		}
	}
	if err := lab_verify_range(module, slice.max(workspace[:]), slice.max(live_words[:])); err != "" do return err
	return first
}

// Each literal from `from` on is well formed and named apart from every one before it.
lab_verify_literals :: proc(data: []Lab_Data, from: int) -> string {
	if from >= len(data) do return ""
	symbols: map[string]bool
	defer delete(symbols)
	for item, i in data {
		if i >= from {
			// A string is UTF-8. Bytes, which only `build.files` makes, are any bytes and have their layout.
			prefix := item.record != "" ? "lab_bytes_" : "lab_str_"
			if item.record == "" && !utf8.valid_string(string(item.bytes)) do return "bad literal bytes"
			digest := sha256_hex(item.bytes)
			defer delete(digest)
			if !strings.has_prefix(item.symbol, prefix) || item.symbol[len(prefix):] != digest || item.symbol in symbols {
				return "bad or duplicate literal symbol"
			}
		}
		symbols[item.symbol] = true
	}
	return ""
}

// Without `identity`, a body the same as the one before but for what its calls are named is taken as verified too, since what they're
// named isn't read here: see lab_verify_early_start, which verifies while they're being named.
lab_verify_range :: proc(module: Lab_Module, workspace, live_words: int, identity := true) -> string {
	v := new(Lab_Verifier)
	defer free(v)
	available := make([]u64, live_words)
	owned := make([]u16, workspace)
	defer delete(available)
	defer delete(owned)
	v.available, v.owned = available, owned
	v.tasks, v.data_count, v.data = module.tasks, len(module.data), module.data
	for &f in module.functions {
		if v.fn != nil && lab_verify_same_body(v.fn, &f, identity) do continue
		if err := lab_verify_body(v, &f); err != "" do return aprintf("%s:%d: %s", f.name, v.pc, err)
	}
	return ""
}

// What the call and getter tables of the functions so far have said.
Lab_Tables :: struct {
	imports: map[string]^Lab_Call,
	ref_payloads: map[string]string,
	getters: map[[2]string]Lab_Field,
}

@(private = "file")
lab_verify_tables :: proc(functions: []Lab_Function, definitions: map[string]^Lab_Function) -> (int, string) {
	t: Lab_Tables
	defer delete(t.imports)
	defer delete(t.ref_payloads)
	defer delete(t.getters)
	return lab_verify_tables_in(functions, definitions, &t)
}

// Whether the tables of parts, each checked on its own, also agree with
// each other. If they don't, check them in order to find the first error:
// this may also refuse a few that would pass in order.
lab_tables_agree :: proc(parts: []Lab_Tables) -> bool {
	all := parts[0]
	for &part in parts[1:] {
		for symbol, call in part.imports {
			prev, found := all.imports[symbol]
			if !found {
				all.imports[symbol] = call
			} else if prev.no_unwind != call.no_unwind ||
			          !lab_verify_same_signature({prev.result, prev.params, prev.takes, prev.records}, {call.result, call.params, call.takes, call.records}) {
				return false
			}
		}
		for option, payload in part.ref_payloads {
			old, known := all.ref_payloads[option]
			if known && old != payload do return false
			all.ref_payloads[option] = payload
		}
		for key, field in part.getters {
			prev, found := all.getters[key]
			if found && prev != field do return false
			all.getters[key] = field
		}
	}
	return true
}

lab_verify_tables_in :: proc(functions: []Lab_Function, definitions: map[string]^Lab_Function, t: ^Lab_Tables) -> (int, string) {
	imports, ref_payloads, getters := &t.imports, &t.ref_payloads, &t.getters
	for &f, i in functions {
		// A repeated table cannot add an import or change an existing
		// signature. Compare lengths too, before indexing unchecked data.
		if i > 0 && lab_same_tables(&functions[i-1], &f) do continue
		for field in f.fields {
			key := [2]string{field.owner, field.member}
			prev, found := getters[key]
			if !lab_verify_layout(.Obj, field.owner) || !lab_verify_name(field.member, "f_") ||
			   !lab_verify_scalar(field.result) || !lab_verify_layout(field.result, field.record) || found && prev != field {
				return i, aprintf("%s.%s: bad getter signature", field.owner, field.member)
			}
			getters[key] = field
		}
		for &call in f.calls {
			symbol := call.symbol
			sig := Lab_Verify_Signature{call.result, call.params, call.takes, call.records}
			if err := lab_verify_signature(sig); err != "" do return i, aprintf("%s: %s", symbol, err)
			if len(call.args) != len(call.params) do return i, aprintf("%s: argument count", symbol)
			if call.deferred != (call.result == .Void) || !call.deferred && !lab_verify_scalar(call.result) && call.result != .Optional {
				return i, aprintf("%s: invalid call result", symbol)
			}
			if def, ok := definitions[symbol]; ok {
				if call.no_unwind do return i, aprintf("%s: a function's call without a guard", symbol)
				if symbol[len("lab_"):] != call.instance ||
				   !lab_verify_same_signature({def.result, def.params[:], def.takes[:], def.records}, sig) {
					return i, aprintf("%s: definition disagrees with call", symbol)
				}
			} else {
				prefix := call.deferred ? "lab_defer_" : "lab_call_"
				name := strings.trim_prefix(symbol, prefix)
				previous, found := imports[symbol]
				prev: Lab_Verify_Signature
				if found do prev = {previous.result, previous.params, previous.takes, previous.records}
				bridge := name != symbol && lab_verify_name(name, "fn_") &&
				          (name == call.instance || strings.trim_suffix(name, "_lent") == call.instance)
				// Result reads include both the arm and box key in the exact
				// symbol, so repeated reads must agree on kind and payload key.
				if found && !lab_verify_same_signature(prev, sig) || !bridge && lab_intrinsic(&call) == "" {
					return i, aprintf("%s: bad bridge signature in %s for %s: %v vs %v", symbol, f.name, call.instance, lab_verify_signature_text(sig), lab_verify_signature_text(prev))
				}
				// Some and get are different imports, but have to agree on the
				// payload of each optional layout. An empty payload key means str.
				if !bridge && !found && (strings.has_prefix(call.instance, "fn_ref_some_") ||
				                        strings.has_prefix(call.instance, "fn_ref_get_")) {
					option, payload := call.records[0], call.records[1]
					if !call.takes[0] do option, payload = payload, option
					if old, known := ref_payloads[option]; known && old != payload {
						return i, aprintf("%s: inconsistent nullable payload for %s", symbol, option)
					}
					ref_payloads[option] = payload
				}
				// Its body is held to what one call of it says.
				if found && previous.no_unwind != call.no_unwind do return i, aprintf("%s: a guard after only some of its calls", symbol)
				if !found do imports[symbol] = &call
			}
		}
	}
	return len(functions), ""
}

lab_verify_name :: proc(name, prefix: string) -> bool {
	if len(name) <= len(prefix) || !strings.has_prefix(name, prefix) do return false
	for c in transmute([]u8)name[len(prefix):] {
		if c != '_' && !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9') do return false
	}
	return true
}

lab_verify_scalar :: proc(kind: Lab_Kind) -> bool {
	return kind == .I64 || kind == .Bool || lab_reference(kind)
}

lab_verify_layout :: proc(kind: Lab_Kind, key: string) -> bool {
	if kind != .Obj do return key == ""
	if len(key) < 2 || len(key) > 9 || key[0] != 'T' do return false
	for c in key[1:] do if c < '0' || c > '9' do return false
	return true
}

Lab_Verify_Signature :: struct {
	result: Lab_Kind,
	params: []Lab_Kind,
	takes: []bool,
	records: []string,
}

// A missing table is shorthand for all empty keys, result first.
lab_verify_key :: proc(records: []string, i: int) -> string {
	return len(records) == 0 ? "" : records[i]
}

lab_verify_signature :: proc(sig: Lab_Verify_Signature) -> string {
	if len(sig.params) != len(sig.takes) || len(sig.params) > LAB_MAX_PARAMS do return "bad parameter or ownership count"
	if len(sig.records) != 0 && len(sig.records) != len(sig.params) + 1 do return "bad record signature"
	if !lab_verify_layout(sig.result, lab_verify_key(sig.records, 0)) do return "bad record signature"
	for kind, i in sig.params {
		if !lab_verify_scalar(kind) || sig.takes[i] && !lab_reference(kind) do return "bad parameter kind or ownership"
		if !lab_verify_layout(kind, lab_verify_key(sig.records, i + 1)) do return "bad record signature"
	}
	return ""
}

// A signature as it's written in a message, with each kind as its text.
lab_verify_signature_text :: proc(sig: Lab_Verify_Signature) -> any {
	Lab_Verify_Signature :: struct {
		result: string,
		params: []string,
		takes: []bool,
		records: []string,
	}
	text := new(Lab_Verify_Signature, context.temp_allocator)
	text^ = {lab_kind_names[sig.result], lab_kind_texts(sig.params, context.temp_allocator), sig.takes, sig.records}
	return any{text, typeid_of(Lab_Verify_Signature)}
}

lab_verify_same_signature :: proc(a, b: Lab_Verify_Signature) -> bool {
	if a.result != b.result || len(a.params) != len(b.params) do return false
	if lab_verify_key(a.records, 0) != lab_verify_key(b.records, 0) do return false
	for kind, i in a.params {
		if kind != b.params[i] || a.takes[i] != b.takes[i] ||
		   lab_verify_key(a.records, i + 1) != lab_verify_key(b.records, i + 1) {
			return false
		}
	}
	return true
}

// Reuse the last fully checked dataflow only if all operations, operands,
// types, edges and local tables agree. The module still checks each import
// and field above. Task mode and literals are shared. On any mismatch let
// lab_verify_body report the usual first error.
lab_verify_same_body :: proc(prev, f: ^Lab_Function, identity := true) -> bool {
	if len(prev.code) != len(f.code) || (prev.file == "") != (f.file == "") do return false
	if !lab_verify_same_signature(
		{prev.result, prev.params[:], prev.takes[:], prev.records},
		{f.result, f.params[:], f.takes[:], f.records},
	) {
		return false
	}
	if !lab_same_tables(prev, f, identity) do return false
	for &ins, i in f.code {
		old := &prev.code[i]
		if ins.op != old.op || ins.kind != old.kind do return false
		if ins.a != old.a || ins.b != old.b || ins.target != old.target do return false
		// Only vary nonzero integer constants: a reference slot requires zero.
		if ins.value != old.value {
			if ins.op != .Const || ins.kind != .I64 || ins.value == 0 || old.value == 0 do return false
		}
		// Panic sites require positive lines. Check every panic pair,
		// even if only the originating arithmetic instruction moved.
		if (ins.line > 0) != (old.line > 0) do return false
		if ins.op == .Panic && ins.line != f.code[old.a].line do return false
	}
	return true
}

@(private = "file")
lab_same_tables :: proc(prev, f: ^Lab_Function, identity := true) -> bool {
	if len(prev.calls) != len(f.calls) || len(prev.fields) != len(f.fields) do return false
	for &field, i in f.fields do if field != prev.fields[i] do return false
	for &call, i in f.calls {
		old := &prev.calls[i]
		if identity && (call.symbol != old.symbol || call.instance != old.instance) || call.deferred != old.deferred ||
		   call.no_release != old.no_release || call.no_unwind != old.no_unwind || call.result != old.result || !slice.equal(call.args, old.args) ||
		   !slice.equal(call.params, old.params) || !slice.equal(call.takes, old.takes) ||
		   !slice.equal(call.records, old.records) {return false}
	}
	return true
}

// Bound a frame's instructions plus parameters independently of physical
// stack slots. Native writers can reuse a slot once a value is dead on every
// outgoing edge. LabInst packs value IDs and branch targets into u16, so this
// bound must stay below 65536. Verification snapshots entry and branch-target
// state once per PC; a frame near this bound with many targets can need tens
// of MiB of transient workspace.
LAB_VERIFY_LIMIT :: 16384
#assert(LAB_VERIFY_LIMIT <= 65535)
LAB_MAX_PARAMS :: 32 // machine words of an ordinary function or call, after expanding options and implicit self
LAB_MAX_ENTRY :: 16 // the same for closure entries, constructors and tables, whose writers encode short offsets

Lab_Verify_Defer :: struct {
	site: int,
	prev: ^Lab_Verify_Defer,
}

Lab_Verify_State :: struct {
	available: []u64,
	owned: []u16,
	failed, pending: bool,
	defers: ^Lab_Verify_Defer,
}

Lab_Verifier :: struct {
	tasks: bool,
	data_count: int,
	data: []Lab_Data,
	fn: ^Lab_Function,
	pc, next: int,
	state: Lab_Verify_State,
	available: []u64,
	owned: []u16,
	incoming: [LAB_VERIFY_LIMIT]Lab_Verify_State,
	seen, queued, borrowed: [LAB_VERIFY_LIMIT]bool,
	immortal: [LAB_VERIFY_LIMIT]bool, // a literal or an immortal call's result: given away without a count
	layouts: [LAB_VERIFY_LIMIT]string,
	pushes: [LAB_VERIFY_LIMIT]Lab_Verify_Defer,
	loaded: [LAB_MAX_PARAMS]int, // pc + 1, or zero if not bound yet
}

// One bit per instruction, including non-values. Each incoming edge copies
// or intersects whole words; the high bits of the last word stay zero.
lab_live_words :: proc(n: int) -> int {return (n+63)/64}

lab_live :: #force_inline proc(s: ^Lab_Verify_State, id: int) -> bool {
	return s.available[id/64] & (u64(1) << uint(id%64)) != 0
}

lab_verify_copy :: proc(dst, src: ^Lab_Verify_State) {
	copy(dst.available, src.available)
	copy(dst.owned, src.owned)
	dst.failed, dst.pending, dst.defers = src.failed, src.pending, src.defers
}

lab_verify_body :: proc(v: ^Lab_Verifier, f: ^Lab_Function) -> string {
	v.fn, v.pc = f, 0
	n := len(f.code)
	if !lab_verify_scalar(f.result) && f.result != .Optional do return "bad result"
	// Checking pc == a at each owned arg isn't enough: a branch in an
	// earlier parameter's slot could skip the transfer on one path.
	for i := len(f.takes)-1; i >= 0; i -= 1 {
		if !f.takes[i] do continue
		if i >= n do return "unbound argument"
		for &ins in f.code[:i] do if ins.op != .Arg do return "owned arguments must be bound at entry"
		break
	}
	v.loaded = {}
	slice.fill(v.seen[:n], false)
	slice.fill(v.queued[:n], false)
	slice.fill(v.borrowed[:n], false)
	slice.fill(v.immortal[:n], false)
	slice.fill(v.layouts[:n], "")
	words := lab_live_words(n)
	row_at :: proc(v: ^Lab_Verifier, row, n, words: int) -> Lab_Verify_State {
		return {available = v.available[row*words:][:words], owned = v.owned[row*n:][:n]}
	}
	v.state = row_at(v, 0, n, words)
	slice.fill(v.incoming[:n], Lab_Verify_State{})
	v.incoming[0] = row_at(v, 1, n, words)
	at := 2
	for &op in f.code {
		if uint(op.target) >= uint(n) do continue // diagnosed at the instruction
		row := &v.incoming[op.target]
		if row.available != nil do continue
		row^ = row_at(v, at, n, words)
		at += 1
	}
	slice.fill(v.incoming[0].available, 0)
	slice.fill(v.incoming[0].owned, 0)
	v.seen[0], v.queued[0] = true, true
	// Take the lowest queued PC first. A backedge can move the cursor
	// backwards if it removes a value assumed live on the first pass.
	v.next = 0
	for v.next < n {
		v.pc = v.next
		v.next += 1
		if !v.queued[v.pc] do continue
		v.queued[v.pc] = false
		if v.incoming[v.pc].available != nil do lab_verify_copy(&v.state, &v.incoming[v.pc])
		if err := lab_verify_op(v); err != "" do return err
	}
	for seen, pc in v.seen[:n] {
		if !seen {
			v.pc = pc
			return "unreachable instruction"
		}
	}
	for at in v.loaded[:len(f.params)] do if at == 0 do return "unbound argument"
	return ""
}

lab_verify_same_defers :: proc(a, b: ^Lab_Verify_Defer) -> bool {
	a, b := a, b
	for a != b {
		if a == nil || b == nil || a.site != b.site do return false
		a, b = a.prev, b.prev
	}
	return true
}

lab_verify_edge :: proc(v: ^Lab_Verifier, dest: int, failed: bool, jump := false) -> string {
	if uint(dest) >= uint(len(v.fn.code)) || dest <= v.pc && !(jump && v.seen[dest] && v.fn.code[dest].op == .Loop) {
		return tprintf("invalid successor %d", dest)
	}
	if v.fn.code[dest].op == .Payload && (dest != v.pc + 1 || v.fn.code[v.pc].op != .Call) {
		return "branch into call result"
	}
	prev, state := &v.incoming[dest], &v.state
	if prev.available == nil {
		// This is the last edge of an ordinary instruction. No jump
		// targets this PC, so nothing can run before its fallthrough.
		assert(dest == v.pc + 1 && v.next == dest && failed == state.failed)
		v.seen[dest], v.queued[dest] = true, true
		return ""
	}
	if v.seen[dest] {
		// Every path must agree on cleanup. Only values available on ALL
		// paths may be used, including on a second trip around a loop.
		if prev.failed != failed || prev.pending != state.pending || !slice.equal(prev.owned, state.owned) ||
		   !lab_verify_same_defers(prev.defers, state.defers) {
			return "incompatible join"
		}
		lost: u64
		for &live, i in prev.available {
			lost |= live &~ state.available[i]
			live &= state.available[i]
		}
		if lost == 0 do return ""
	} else {
		v.seen[dest] = true
		lab_verify_copy(prev, state)
		prev.failed = failed
	}
	v.queued[dest] = true
	v.next = min(v.next, dest)
	return ""
}

lab_verify_use :: proc(v: ^Lab_Verifier, id: int, kind: Lab_Kind, record := "") -> string {
	if uint(id) >= uint(len(v.fn.code)) || !lab_live(&v.state, id) || v.fn.code[id].kind != kind {
		return tprintf("expected live %s value %%%d", lab_kind_names[kind], id)
	}
	if record != "" && v.layouts[id] != record do return tprintf("wrong record layout for %%%d", id)
	// An immutable field may outlive its parent only while retained.
	parent := id
	for v.state.owned[parent] == 0 && v.borrowed[parent] && v.fn.code[parent].op == .Field {
		parent = v.fn.code[parent].a
		if !lab_live(&v.state, parent) do return tprintf("expired field borrow from %%%d", parent)
	}
	return ""
}

lab_verify_consume :: proc(v: ^Lab_Verifier, id: int) -> string {
	if v.state.owned[id] == 0 && v.immortal[id] do return ""
	if v.state.owned[id] == 0 do return tprintf("no ownership of %%%d", id)
	v.state.owned[id] -= 1
	if v.state.owned[id] == 0 && !v.borrowed[id] do v.state.available[id/64] &~= u64(1) << uint(id%64)
	return ""
}
