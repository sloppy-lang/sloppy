package sloppy

Lab_IR_Trace :: struct {
	drop, trace, label: string,
	root: bool,
}

// Generate both walks from exactly the same shape. The collector follows
// edges through immutable objects too, but starts only at registered roots.
lab_ir_drop :: proc(p: ^Lab_IR_Program, entries: ^[dynamic]Lab_Function, name, label: string, shape: Lab_Mem_Shape, refuse := "") -> bool {
	// Off the main thread, a helper's rows are taken in order once it's built: see lab_ir_helpers.
	traces, shares := &p.traces, &p.shares
	if s := lab_ir_spec(); s != nil do traces, shares = &s.traces, &s.shares
	drop, ok := lab_mem_function(p.gen, name, .Drop, shape)
	if !ok do return false
	append(entries, drop)
	// Unlike the collector, a worker must see every counted edge, even
	// through acyclic aggregates. The runtime uses drop as the type key.
	if p.gen.needs_shares {
		if refuse != "" {
			append(shares, Lab_Share_Row{name, "", refuse})
		} else {
			share, made := lab_mem_function(p.gen, aprintf("share_%s", name), .Share, shape)
			if !made do return false
			append(entries, share)
			append(shares, Lab_Share_Row{name, share.name, ""})
		}
	}
	if !p.gen.has_roots do return true
	needed := shape.root
	for slot in shape.slots do needed ||= slot.visit != .None
	for arm in shape.arms do for slot in arm do needed ||= slot.visit != .None
	if !needed do return true
	trace, made := lab_mem_function(p.gen, aprintf("trace_%s", name), .Trace, shape)
	if !made do return false
	append(entries, trace)
	append(traces, Lab_IR_Trace{name, trace.name, label, shape.root})
	return true
}

// The runtime retains pointers into this array. Give it static storage,
// with data relocations to the writer's drop and trace entries. SlCycleType
// on Linux amd64 has three pointers followed by a bool and padding.
lab_ir_trace_data :: proc(rows: []Lab_IR_Trace, data: ^[dynamic]Lab_Datum) {
	if len(rows) == 0 do return
	table := Lab_Datum{name = "sl_cycle_types", bytes = make([]u8, len(rows)*32), fixed = true}
	for row, i in rows {
		base := i*32
		label := Lab_Datum{name = aprintf("lab_cycle_name_%d", i), bytes = make([]u8, len(row.label)+1), fixed = true}
		copy(label.bytes, transmute([]u8)row.label)
		append(data, label)
		append(&table.refs, Lab_Datum_Ref{base, row.drop, 0}, Lab_Datum_Ref{base+8, row.trace, 0}, Lab_Datum_Ref{base+16, label.name, 0})
		if row.root do table.bytes[base+24] = 1
	}
	append(data, table)
}
