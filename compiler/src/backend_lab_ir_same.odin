package sloppy

import "core:hash/xxhash"
import "core:strings"

// In a release, the functions made from layouts that come out the same are one. `some` for two kinds of object, or the drop of two records
// that hold one string each, differ in their names alone, and LLVM would optimize and write them all: most of a large app's are such copies.
//
// Two are the same if their instructions are, and what they call is one function or the same in turn. The bodies someone wrote are left
// alone: few come out the same. So are small ones that a loop calls: see `LAB_SAME_SMALL`.
lab_ir_same :: proc(p: ^Lab_IR_Program, entries: ^[dynamic]Lab_Function) {
	n := len(entries)
	at := make(map[string]int, n, context.temp_allocator)
	for &f, i in entries {
		at[f.name] = i
		// That it can't start a panic may be known by its name alone, which it can lose here.
		if lab_quiet_by_name(f.name) do f.no_unwind = true
		for &call in f.calls do if lab_quiet_by_name(call.symbol) do call.no_unwind = true
	}
	// Each is known by its own instructions first. Every round then tells apart two that call, in the same place, two that aren't the same,
	// until a round finds no more. Two in a circle of calls are told apart as any others are.
	is, next := make([]u128, n, context.temp_allocator), make([]u128, n, context.temp_allocator)
	calls := make([][dynamic]int, n, context.temp_allocator)
	b := make([dynamic]u8, 0, 4096, context.temp_allocator)
	lab_same_instructions(p, entries[:], at, is, calls)
	called := make([]u128, n, context.temp_allocator)
	// Emptied each round, as nothing is given back here, and types that each hold the next take as many rounds as there are of them.
	seen := make(map[u128]struct {}, n, context.temp_allocator)
	for round, found := 1, 0; ; round += 1 {
		clear(&seen)
		for i in 0 ..< n {
			clear(&b)
			lab_same_put(&b, is[i])
			for j in calls[i] do lab_same_put(&b, is[j])
			next[i] = xxhash.XXH3_128(b[:])
			seen[next[i]] = {}
		}
		is, next = next, is
		// One that stands for others is named by what it is, so an edit that adds a type with its layout, or takes one away, leaves the name
		// as it was. The number of rounds can change with an edit, so the name is from an early one.
		if round == LAB_SAME_NAMED do copy(called, is)
		if round >= LAB_SAME_NAMED && len(seen) == found do break
		found = len(seen)
	}

	apart := lab_same_in_loops(p, entries[:], at)
	copies := make(map[u128]int, n, context.temp_allocator)
	names := make(map[u128]string, n, context.temp_allocator)
	for f, i in entries {
		switch lab_same_called(f.name) {
		case .For_A_Type: copies[is[i]] += 1
		// A call finds this one by the name it has, so its copies are called that.
		case .As_It_Is: if is[i] not_in names {
			names[is[i]] = f.name
			copies[is[i]] += 1
		}
		case .By_C:
		}
	}
	taken := make(map[string]struct {}, context.temp_allocator)
	renamed := make(map[string]string, n, context.temp_allocator)
	kept := 0
	for f, i in entries {
		f := f
		if lab_same_called(f.name) == .For_A_Type && copies[is[i]] > 1 && f.name not_in apart {
			name, made := names[is[i]]
			if !made {
				// What walks a type is named in a table, and LLVM's writer knows it by how its name starts, to put it with what it's for.
				walk := strings.has_prefix(f.name, "trace_") ? "trace_" : strings.has_prefix(f.name, "share_") ? "share_" : ""
				name = aprintf("%slab_same_%032x", walk, called[i])
				for (name in taken) do name = aprintf("%s_", name)
				taken[name] = {}
				names[is[i]] = name
			}
			renamed[f.name] = name
			if made do continue
			f.name = name
		}
		entries[kept] = f
		kept += 1
	}
	resize(entries, kept)
	if len(renamed) == 0 do return

	now :: proc(renamed: map[string]string, name: string) -> string {return renamed[name] or_else name}
	for &f in entries {
		for &call in f.calls do call.symbol = now(renamed, call.symbol)
		for op in f.code do if op.op == .Symbol do f.records[op.a] = now(renamed, f.records[op.a])
	}
	for _, &d in p.direct do if d.kind == .Symbol || d.kind == .Renamed do d.symbol = strings.clone_to_cstring(now(renamed, string(d.symbol)))
	for from, to in renamed do if from not_in p.direct do p.direct[from] = {kind = .Renamed, symbol = strings.clone_to_cstring(to)}
	for &d in p.const_data do for &ref in d.refs do ref.name = now(renamed, ref.name)

	// A row for each drop that's left, and `main` says how many.
	drops := make(map[string]struct {}, context.temp_allocator)
	kept = 0
	for row in p.shares {
		row := Lab_Share_Row{now(renamed, row.drop), now(renamed, row.trace), row.refuse}
		if row.drop in drops do continue
		drops[row.drop] = {}
		p.shares[kept] = row
		kept += 1
	}
	resize(&p.shares, kept)
	clear(&drops)
	kept = 0
	for row in p.traces {
		row := Lab_IR_Trace{now(renamed, row.drop), now(renamed, row.trace), row.label, row.root}
		if row.drop in drops do continue
		drops[row.drop] = {}
		p.traces[kept] = row
		kept += 1
	}
	resize(&p.traces, kept)
	for &f in entries do if f.name == "main" {
		if at := p.share_count_at; at > 0 do f.code[at].value = i64(len(p.shares))
		if at := p.trace_count_at; at > 0 do f.code[at].value = i64(len(p.traces))
	}
	lab_same_drop_unused(p, entries, &apart)
	lab_ir_name_order(entries, nil)
}

LAB_SAME_NAMED :: 3

// LLVM writes a small function into what calls it, but only if they're in the same part of the program. One that many types share is in one
// part, so a loop in another calls it, which takes longer than what most of these do. So one of up to this many instructions stays apart if a loop
// calls it, and so does one that such a one calls.
LAB_SAME_SMALL :: 30

// Those, by name.
@(private = "file")
lab_same_in_loops :: proc(p: ^Lab_IR_Program, all: []Lab_Function, at: map[string]int) -> map[string]bool {
	apart := make(map[string]bool, context.temp_allocator)
	seen := make([]bool, len(all), context.temp_allocator)
	todo := make([dynamic]int, context.temp_allocator)
	look :: proc(p: ^Lab_IR_Program, f: ^Lab_Function, loops: []bool, all: []Lab_Function, at: map[string]int, seen: []bool, todo: ^[dynamic]int) {
		for op, pc in f.code do if (op.op == .Call || op.op == .Defer_Call) && (loops == nil || loops[pc]) {
			i, ours := at[lab_same_direct(p, f.calls[op.a].symbol)]
			if !ours || seen[i] || len(all[i].code) > LAB_SAME_SMALL do continue
			seen[i] = true
			append(todo, i)
		}
	}
	for some in ([][]Lab_Function{all, p.module.functions[:]}) do for &f in some {
		if loops := lab_same_loops(&f); loops != nil do look(p, &f, loops, all, at, seen, &todo)
	}
	for len(todo) > 0 {
		f := &all[pop(&todo)]
		if lab_same_called(f.name) == .For_A_Type do apart[f.name] = false
		look(p, f, nil, all, at, seen, &todo)
	}
	return apart
}

// Which of a function's instructions run once for each round of a loop: those that lead back to where it starts. What only leads out of it, as the
// cleanup after a panic or what a `try` returns does, runs once at most. Nothing, if it has no loop.
@(private = "file")
lab_same_loops :: proc(f: ^Lab_Function) -> []bool {
	ends: []int // by where a loop starts, past the last jump back there
	for op, pc in f.code do if op.op == .Jump && op.target <= pc {
		if ends == nil do ends = make([]int, len(f.code), context.temp_allocator)
		ends[op.target] = pc + 1
	}
	if ends == nil do return nil
	loop, back := make([]bool, len(f.code), context.temp_allocator), make([]bool, len(f.code) + 1, context.temp_allocator)
	for end, head in ends do for pc := end - 1; pc >= head; pc -= 1 {
		op := f.code[pc]
		goes := op.target > pc && op.target < end && back[op.target]
		#partial switch op.op {
		case .Jump: goes ||= op.target == head
		case .Return, .Some, .None, .Unwind:
		case: goes ||= pc + 1 < end && back[pc + 1]
		}
		back[pc] = goes
		loop[pc] ||= goes
	}
	return loop
}

// What a call by this name reaches.
@(private = "file")
lab_same_direct :: proc(p: ^Lab_IR_Program, name: string) -> string {
	d, ok := p.direct[name]
	return ok && (d.kind == .Renamed || d.kind == .Symbol) ? string(d.symbol) : name
}

// One that's apart goes too, if only copies that are gone called it.
@(private = "file")
lab_same_drop_unused :: proc(p: ^Lab_IR_Program, entries: ^[dynamic]Lab_Function, apart: ^map[string]bool) {
	Reach :: struct {
		p:     ^Lab_IR_Program,
		apart: ^map[string]bool, // whether each is used
		at:    map[string]int,
		todo:  [dynamic]int,
	}
	reach :: proc(r: ^Reach, name: string) {
		name := lab_same_direct(r.p, name)
		if used, ok := r.apart[name]; ok && !used {
			r.apart[name] = true
			append(&r.todo, r.at[name])
		}
	}
	uses :: proc(r: ^Reach, f: Lab_Function) {
		for call in f.calls do reach(r, call.symbol)
		for op in f.code do if op.op == .Symbol do reach(r, f.records[op.a])
	}
	r := Reach{p, apart, make(map[string]int, len(entries), context.temp_allocator), make([dynamic]int, context.temp_allocator)}
	for f, i in entries do r.at[f.name] = i
	for f in entries do if f.name not_in apart do uses(&r, f)
	for f in p.module.functions do uses(&r, f)
	for row in p.shares {
		reach(&r, row.drop)
		reach(&r, row.trace)
	}
	for row in p.traces {
		reach(&r, row.drop)
		reach(&r, row.trace)
	}
	for d in p.const_data do for ref in d.refs do reach(&r, ref.name)
	for len(r.todo) > 0 do uses(&r, entries[pop(&r.todo)])
	kept := 0
	for f in entries do if apart[f.name] or_else true {
		entries[kept] = f
		kept += 1
	}
	resize(entries, kept)
}

// Who calls a function by its name: what's lowered for the types it's made for, by the name they give it; a lowering that has the name
// written out; or C.
@(private = "file")
lab_same_called :: proc(name: string) -> enum u8 {For_A_Type, As_It_Is, By_C} {
	for prefix in ([]string{"lab_call_", "lab_drop_", "lab_held_", "lab_cut_", "share_", "trace_", "conv_", "clone_", "eq_", "hash_", "khash_",
	                        "table_", "fn_", "lambda_ir_"}) {
		if strings.has_prefix(name, prefix) do return .For_A_Type
	}
	return strings.has_prefix(name, "lab_") ? .As_It_Is : .By_C
}

@(private = "file")
lab_same_put :: proc(b: ^[dynamic]u8, key: u128) {
	bytes := transmute([16]u8)key
	append(b, ..bytes[:])
}

// What each function is but for which of the others it calls, and those, in order.
@(private = "file")
lab_same_instructions :: proc(p: ^Lab_IR_Program, all: []Lab_Function, at: map[string]int, is: []u128, calls: [][dynamic]int) {
	Text :: [dynamic]u8
	number :: proc(b: ^Text, n: int) {
		bytes := transmute([8]u8)i64(n)
		append(b, ..bytes[:])
	}
	text :: proc(b: ^Text, s: string) {
		number(b, len(s))
		append(b, s)
	}
	kinds :: proc(b: ^Text, kinds: []Lab_Kind) {
		number(b, len(kinds))
		for k in kinds do append(b, u8(k))
	}
	function :: proc(b: ^Text, at: map[string]int, calls: ^[dynamic]int, name: string) {
		if i, ours := at[name]; ours {
			append(b, 1)
			append(calls, i)
		} else {
			append(b, 0)
			text(b, name)
		}
	}
	// The runtime knows a type by its drop: what shares it, and what walks it for the collector. So a drop is also what its rows say.
	shares := make(map[string]Lab_Share_Row, len(p.shares), context.temp_allocator)
	traces := make(map[string]Lab_IR_Trace, len(p.traces), context.temp_allocator)
	for row in p.shares do shares[row.drop] = row
	for row in p.traces do traces[row.drop] = row
	b := make(Text, 0, 1 << 16, context.temp_allocator)
	for f, i in all {
		clear(&b)
		to := &calls[i]
		to^ = make([dynamic]int, 0, len(f.calls), context.temp_allocator)
		append(&b, u8(f.result), u8(f.c_form), u8(f.c_addresses), u8(f.c_gives_address), u8(f.no_unwind))
		text(&b, f.frame)
		kinds(&b, f.params[:])
		number(&b, len(f.takes))
		for t in f.takes do append(&b, u8(t))
		number(&b, len(f.code))
		for op in f.code {
			append(&b, u8(op.op), u8(op.kind))
			for n in ([]int{op.a, op.b, op.target, int(op.value), op.line}) do number(&b, n)
			#partial switch op.op {
			case .Symbol: function(&b, at, to, f.records[op.a])
			case .Text:   text(&b, f.records[op.a])
			case .Byte_At, .Div, .Rem, .Panic: text(&b, f.file) // its message says where it is
			}
		}
		number(&b, len(f.calls))
		for c in f.calls {
			append(&b, u8(c.result), u8(c.deferred), u8(c.no_release), u8(c.immortal), u8(c.lent), u8(c.no_unwind))
			kinds(&b, c.params)
			number(&b, len(c.args))
			for a in c.args do number(&b, a)
			function(&b, at, to, c.symbol)
		}
		number(&b, len(f.fields))
		for x in f.fields {
			text(&b, x.owner)
			text(&b, x.member)
			text(&b, x.record)
			append(&b, u8(x.result), u8(x.mutable))
		}
		number(&b, len(f.outside))
		for o in f.outside do text(&b, o)
		number(&b, len(f.widens))
		for w in f.widens {
			number(&b, w.outside)
			number(&b, w.op)
		}
		if row, ok := shares[f.name]; ok {
			append(&b, 's')
			text(&b, row.refuse)
			if row.trace != "" do function(&b, at, to, row.trace)
		}
		if row, ok := traces[f.name]; ok {
			append(&b, 't', u8(row.root))
			text(&b, row.label)
			function(&b, at, to, row.trace)
		}
		is[i] = xxhash.XXH3_128(b[:])
	}
}
